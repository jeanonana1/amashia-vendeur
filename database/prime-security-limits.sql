-- =====================================================================
-- • 3 commandes en cours maximum par livreur (réglable par l'admin) : au-delà, plus de
--   nouvelles commandes ni de notifications (Prime et marketplace).
-- • Mode Lancement : si aucun livreur n'a un plafond suffisant pour un colis de valeur,
--   attribution automatique au meilleur livreur proche (le plus de livraisons réussies,
--   puis le plus ancien). Migration additive (fonctions remplacées).
-- =====================================================================
alter table public.security_settings add column if not exists max_active_orders integer not null default 3;

create or replace function public.courier_delivered_count(_courier uuid) returns integer language sql stable security definer set search_path = public as $$
  select ((select count(*) from deliveries where courier_id = _courier and status = 'delivered') + (select count(*) from delivery_requests where courier_id = _courier and status = 'livre'))::int
$$;
create or replace function public.courier_active_count(_courier uuid) returns integer language sql stable security definer set search_path = public as $$
  select ((select count(*) from deliveries where courier_id = _courier and status in ('assigned', 'picked_up', 'in_transit'))
        + (select count(*) from delivery_requests where courier_id = _courier and status in ('accepte', 'en_route')))::int
$$;
create or replace function public.courier_max_active() returns integer language sql stable security definer set search_path = public as $$
  select coalesce((select max_active_orders from security_settings where id = 1), 3)
$$;

-- meilleur livreur proche pour une commande marketplace (mode Lancement, colis au-dessus des plafonds)
create or replace function public.best_courier_for_order(o orders) returns uuid language sql stable security definer set search_path = public as $$
  select c.id from couriers c
  where public.courier_ready(c) and c.availability <> 'offline' and not coalesce(c.company_disabled, false)
    and public.courier_active_count(c.id) < public.courier_max_active()
    and lower(coalesce(c.city, '')) = lower(coalesce(public.order_courier_city(o), ''))
    and (c.last_loc_at is null or c.last_loc_at < now() - interval '10 minutes' or exists (
      select 1 from order_items i join sellers s on s.id = i.seller_id
      where i.order_id = o.id and s.pickup_lat is not null and public.geo_km(c.last_lat, c.last_lng, s.pickup_lat, s.pickup_lng) <= 10))
  order by (c.last_loc_at > now() - interval '10 minutes') desc nulls last, public.courier_delivered_count(c.id) desc, c.created_at asc
  limit 1
$$;

CREATE OR REPLACE FUNCTION public.dispatch_eligible(o orders, c couriers)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare age double precision; d double precision; fresh boolean; chosen uuid; cands uuid[]; npts int;
begin
  -- commande pas encore confirmée par le Calling Center : invisible pour les livreurs
  if o.cc_needs_confirm and o.cc_confirmed_at is null then return null; end if;
  if c.id is null or c.status <> 'active' or c.availability = 'offline' then return null; end if;
  -- nouveau livreur : aucune commande pendant ses 2 premiers jours
  if not public.courier_ready(c) then return null; end if;
  -- 3 commandes en cours au maximum : plus de nouvelles commandes ni de notifications
  if public.courier_active_count(c.id) >= public.courier_max_active() then return null; end if;
  -- valeur de la commande : plafond global de la plateforme et plafond du livreur (sauf validation manuelle de l'admin)

  if c.city is not null and lower(order_courier_city(o)) <> lower(c.city) then return null; end if;
  if exists (select 1 from courier_declines x where x.order_id = o.id and x.courier_id = c.id) then return null; end if;
  age := extract(epoch from now() - coalesce((select min(f.created_at) from courier_feed f where f.order_id = o.id and f.kind = 'new_order'), o.created_at));
  -- plafond de valeur du niveau du livreur : un nouveau livreur ne reçoit pas de colis de valeur
  if coalesce(o.total_fcfa, 0) > coalesce(public.courier_cap(c.id), 2147483647) then
    -- mode Lancement : au bout de 2 minutes sans livreur assez expérimenté, la commande va au meilleur livreur proche
    if not (public.security_city_mode(c.city) = 'lancement' and age >= 120 and public.best_courier_for_order(o) = c.id) then return null; end if;
  end if;
  fresh := c.last_loc_at is not null and c.last_loc_at > now() - interval '10 minutes';
  -- points de retrait : chaque boutique de la commande qui a une position
  select count(*), min(case when fresh then geo_km(c.last_lat, c.last_lng, p.lat, p.lng) end) into npts, d
  from (select distinct s.pickup_lat lat, s.pickup_lng lng from order_items i join sellers s on s.id = i.seller_id
        where i.order_id = o.id and i.seller_status <> 'cancelled' and s.pickup_lat is not null and s.pickup_lng is not null) p;
  if npts = 0 or age > 120 then return jsonb_build_object('km', d, 'wave', 3); end if;   -- aucune boutique localisée ou vague 3 : toute la ville
  if d is null or d > 6 then return null; end if;                                         -- hors zone (ou position inconnue) pendant les vagues 1 et 2
  if age > 45 then return jsonb_build_object('km', d, 'wave', 2); end if;
  -- vague 1 : pour chaque boutique, le livreur disponible le plus proche ; si ce ne sont pas les mêmes, tirage au sort
  select array_agg(distinct n.cid order by n.cid) into cands from (
    select (select x.id from couriers x
            where x.status = 'active' and x.availability = 'available' and x.last_loc_at > now() - interval '10 minutes'
              and (x.city is null or lower(x.city) = lower(order_courier_city(o)))
              and not exists (select 1 from courier_declines y where y.order_id = o.id and y.courier_id = x.id)
              and not exists (select 1 from deliveries z where z.courier_id = x.id and z.status in ('assigned', 'picked_up', 'in_transit'))
            order by geo_km(x.last_lat, x.last_lng, p.lat, p.lng) limit 1) cid
    from (select distinct s.pickup_lat lat, s.pickup_lng lng from order_items i join sellers s on s.id = i.seller_id
          where i.order_id = o.id and i.seller_status <> 'cancelled' and s.pickup_lat is not null and s.pickup_lng is not null) p) n
  where n.cid is not null;
  if coalesce(array_length(cands, 1), 0) = 0 then return null; end if;
  chosen := cands[1 + (abs(hashtext(o.id::text)) % array_length(cands, 1))];
  if chosen = c.id then return jsonb_build_object('km', d, 'wave', 1, 'exclusive_until', now() + make_interval(secs => greatest(0, 45 - age))); end if;
  return null;
end $function$

;
CREATE OR REPLACE FUNCTION public.courier_accept(_order uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare c couriers := current_courier(); o orders; d deliveries;
begin
  if c.id is null then raise exception 'Compte livreur non activé.'; end if;
  if not public.courier_device_ok(c) then raise exception 'Ce téléphone n''est pas encore enregistré : enregistrez-le pour recevoir et accepter des commandes.'; end if;
  if public.courier_active_count(c.id) >= public.courier_max_active() then raise exception 'Vous avez déjà % commandes en cours : livrez-en une avant d''en accepter une nouvelle.', public.courier_max_active(); end if;
  select * into o from orders where id = _order for update;
  if o.id is null or o.status in ('Annulée', 'Livrée') then raise exception 'Cette commande n''est plus disponible.'; end if;
  select * into d from deliveries where order_id = _order for update;
  if d.id is not null and d.status in ('assigned', 'picked_up', 'in_transit', 'delivered') then
    if d.courier_id = c.id then return courier_order_json(o, d, true); end if;
    raise exception 'Trop tard : un autre livreur a déjà pris cette commande.';
  end if;
  if dispatch_eligible(o, c) is null then raise exception 'Cette commande est proposée en priorité à un livreur plus proche de la boutique.'; end if;
  insert into deliveries (order_id, courier_id, carrier_id, courier_pay, status)
  values (_order, c.id, c.carrier_id, c.pay_per_delivery, 'assigned')
  on conflict (order_id) do update set courier_id = excluded.courier_id, carrier_id = excluded.carrier_id, courier_pay = excluded.courier_pay,
    status = 'assigned', assigned_at = now(), picked_at = null, failed_at = null, updated_at = now()
  returning * into d;
  update couriers set availability = 'busy' where id = c.id and availability = 'available';
  perform add_order_event(_order, 'courier_assigned', 'Livreur affecté : ' || split_part(c.full_name, ' ', 1));
  perform courier_set_order_status(_order, 'preparing');
  return courier_order_json(o, d, true);
end $function$

;
CREATE OR REPLACE FUNCTION public.net_request_respond(_id uuid, _accept boolean, _courier uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare c couriers := public.net_courier_self(); r delivery_requests;
begin
  select * into r from delivery_requests where id = _id for update;
  if c.id is null then raise exception 'Seul le livreur sollicité peut accepter ou décliner une course, depuis l''application Prime.'; end if;
  if r.id is null or r.courier_id is distinct from c.id then raise exception 'Cette demande ne vous est pas destinée.'; end if;
  if not public.courier_device_ok(c) then raise exception 'Les courses s''acceptent uniquement dans l''application Prime, sur votre téléphone enregistré.'; end if;
  if r.status <> 'en_attente' then raise exception 'Cette demande n''est plus en attente.'; end if;
  if not _accept then
    perform public.net_req_event(r.id, 'en_attente', 'Le livreur a décliné : recherche du suivant');
    update delivery_requests set respond_before = null where id = r.id;
    perform public.net_request_assign(r.id);
    return jsonb_build_object('ok', true);
  end if;
  if c.status <> 'active' or (c.network_kind = 'independant' and c.network_status <> 'actif') or c.company_disabled then raise exception 'Votre compte n''est pas actif.'; end if;
  if public.courier_active_count(c.id) >= public.courier_max_active() then raise exception 'Vous avez déjà % courses en cours : livrez-en une avant d''en accepter une nouvelle.', public.courier_max_active(); end if;
  update delivery_requests set status = 'accepte', accepted_at = now(), respond_before = null, updated_at = now() where id = r.id;
  perform public.net_req_event(r.id, 'accepte', 'Course acceptée par ' || split_part(c.full_name, ' ', 1));
  return jsonb_build_object('ok', true, 'courier', c.full_name);
end $function$

;
CREATE OR REPLACE FUNCTION public.admin_save_security_settings(_p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  perform public.admin_guard('admin_save_security_settings');
  update security_settings set
    global_cap = greatest(1000, coalesce((_p->>'global_cap')::int, global_cap)),
    launch_max = greatest(1, coalesce((_p->>'launch_max')::int, launch_max)),
    growth_max = greatest(2, coalesce((_p->>'growth_max')::int, growth_max)),
    min_ratings = greatest(0, coalesce((_p->>'min_ratings')::int, min_ratings)),
    launch_course_factor = least(1, greatest(0.05, coalesce((_p->>'launch_course_factor')::numeric, launch_course_factor))),
    growth_course_factor = least(1, greatest(0.05, coalesce((_p->>'growth_course_factor')::numeric, growth_course_factor))),
    growth_cap_factor = least(10, greatest(1, coalesce((_p->>'growth_cap_factor')::numeric, growth_cap_factor))),
    max_active_orders = least(20, greatest(1, coalesce((_p->>'max_active_orders')::int, max_active_orders))),
    levels = case when jsonb_typeof(_p->'levels') = 'array' and jsonb_array_length(_p->'levels') = 5 then _p->'levels' else levels end,
    updated_at = now(), updated_by = auth.uid()
  where id = 1;
  perform public.net_log('security_settings_update', 'settings', null, left((_p - 'levels')::text, 300));
  return public.admin_security_settings();
end $function$

;
create or replace function public.net_request_assign(_req uuid, _tariff uuid default null)
returns void language plpgsql security definer set search_path = public as $function$
declare r delivery_requests; o record; cc couriers; tries int := 0; capped boolean := true; best boolean := false; cap_hit boolean := false;
  skipped uuid[] := '{}'; mx int := public.courier_max_active(); city text;
begin
  select * into r from delivery_requests where id = _req for update;
  if r.id is null or r.status <> 'en_attente' then return; end if;
  select d.city into city from cm_districts d where d.id = r.pickup_district_id;
  loop
    tries := tries + 1;
    exit when tries > 30;
    select * into o from public.net_request_offers_raw(r.pickup_district_id, r.dropoff_district_id, r.parcel_size, r.tried || skipped, r.pickup_lat, r.pickup_lng) x
      where (_tariff is null or tries > 1 or x.tariff_id = _tariff)
        and (not best or x.distance_km is null or x.distance_km <= 10)
      order by case when best then x.done end desc nulls last, x.distance_km nulls last, x.price, x.covers_pickup desc, x.done desc limit 1;
    if o.tariff_id is null then
      -- mode Lancement : aucun livreur assez expérimenté → meilleur livreur proche (le plus de livraisons réussies, le plus ancien)
      if cap_hit and capped and public.security_city_mode(city) = 'lancement' then
        capped := false; best := true; skipped := '{}'; continue;
      end if;
      update delivery_requests set tariff_id = null, courier_id = null, carrier_id = null, respond_before = null, updated_at = now() where id = r.id;
      perform public.net_req_event(r.id, 'en_attente', case when cap_hit then 'Colis de valeur : recherche d''un livreur suffisamment expérimenté' else 'Recherche d''un livreur par l''équipe Amachia Prime' end);
      return;
    end if;
    if o.carrier_id is null then
      -- livreur indépendant : déjà 3 courses en cours, ou plafond de valeur trop bas → offre suivante
      if public.courier_active_count(o.courier_id) >= mx then skipped := skipped || o.courier_id; continue; end if;
      if capped and r.value_approved_at is null and coalesce(r.declared_value, 0) > coalesce(public.courier_cap(o.courier_id), 2147483647) then
        skipped := skipped || o.courier_id; cap_hit := true; continue;
      end if;
      update delivery_requests set tariff_id = o.tariff_id, courier_id = o.courier_id, carrier_id = null,
        respond_before = now() + interval '10 minutes', tried = tried || o.courier_id, updated_at = now() where id = r.id;
      perform public.net_req_event(r.id, 'en_attente', 'Demande envoyée à ' || o.name || coalesce(' (à ' || o.distance_km::text || ' km)', ''));
      return;
    end if;
    -- offre d'une entreprise : son livreur le plus adapté (le plus proche ; en secours Lancement : le plus expérimenté)
    select c.* into cc from couriers c left join lateral public.net_courier_pos(c) p on true
    where c.carrier_id = o.carrier_id and public.courier_ready(c) and not c.company_disabled and c.user_id is not null
      and c.availability <> 'offline' and not (c.id = any(r.tried)) and public.courier_active_count(c.id) < mx
      and (not capped or r.value_approved_at is not null or coalesce(r.declared_value, 0) <= coalesce(public.courier_cap(c.id), 2147483647))
      and not (r.parcel_size = 'volumineux' and c.vehicle_type in ('velo', 'pied'))
    order by case when best then public.courier_delivered_count(c.id) end desc nulls last, case when best then c.created_at end asc nulls last,
      public.net_km(r.pickup_lat, r.pickup_lng, p.lat, p.lng) nulls last, c.last_seen_at desc nulls last limit 1;
    if cc.id is not null then
      update delivery_requests set tariff_id = o.tariff_id, courier_id = cc.id, carrier_id = o.carrier_id,
        respond_before = now() + interval '10 minutes', tried = tried || cc.id, updated_at = now() where id = r.id;
      perform public.net_req_event(r.id, 'en_attente', 'Demande envoyée à ' || split_part(cc.full_name, ' ', 1) || ' (' || o.name || ')');
      return;
    end if;
    -- personne dans cette entreprise : était-ce à cause du plafond ?
    if capped and exists (select 1 from couriers c where c.carrier_id = o.carrier_id and public.courier_ready(c) and not c.company_disabled and c.user_id is not null
        and c.availability <> 'offline' and not (c.id = any(r.tried)) and public.courier_active_count(c.id) < mx) then cap_hit := true; end if;
    skipped := skipped || o.carrier_id;
  end loop;
end $function$;
