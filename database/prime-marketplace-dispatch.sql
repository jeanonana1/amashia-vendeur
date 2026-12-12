-- MODÈLE ÉCONOMIQUE — Étape 5 : commandes de la marketplace Amachia Client. Elles arrivent d'abord dans l'espace admin :
-- bouton « Confirmer et envoyer aux livreurs ». Rémunération identique aux courses Prime : prix du moteur Amachia (distance
-- boutique → client, supplément si le livreur est loin), commission prélevée sur le crédit des externes ; internes = prime par course.
-- Programme Prime client de la marketplace : inchangé. Additif.
alter table public.orders add column if not exists dispatch_confirmed_at timestamptz, add column if not exists dispatch_confirmed_by uuid;
-- commandes déjà en cours : considérées comme confirmées (rien n'est bloqué)
update public.orders set dispatch_confirmed_at = coalesce(cc_confirmed_at, created_at) where dispatch_confirmed_at is null;
alter table public.deliveries add column if not exists commission int, add column if not exists pricing jsonb;

-- Prix de la course marketplace pour ce livreur (même moteur que Prime)
create or replace function public.market_delivery_quote(o orders, c couriers)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare pp prime_pricing; g jsonb; clat float8; clng float8; slat float8; slng float8; km numeric; ckm numeric; q jsonb; fresh boolean;
begin
  select * into pp from prime_pricing where id = 1;
  g := public.order_gps(o.address_details);
  if g is not null then clat := (g->>'lat')::float8; clng := (g->>'lng')::float8;
  else select d.lat, d.lng into clat, clng from cm_districts d where lower(d.city) = lower(o.city) and lower(d.name) = lower(coalesce(o.district, '')) and d.lat is not null limit 1; end if;
  fresh := c.id is not null and c.last_loc_at is not null and c.last_loc_at > now() - interval '10 minutes';
  select s.pickup_lat, s.pickup_lng into slat, slng from order_items i join sellers s on s.id = i.seller_id
  where i.order_id = o.id and i.seller_status <> 'cancelled' and s.pickup_lat is not null
  order by case when fresh then public.geo_km(c.last_lat, c.last_lng, s.pickup_lat, s.pickup_lng) end nulls last limit 1;
  if slat is not null and clat is not null then km := public.geo_km(slat, slng, clat, clng)::numeric * pp.road_factor; end if;
  if fresh and slat is not null then ckm := public.geo_km(c.last_lat, c.last_lng, slat, slng)::numeric * pp.road_factor; end if;
  q := public.prime_price_calc(coalesce(km, 3), 'petit', false, 'moto'::text, false, ckm);
  return q || jsonb_build_object('internal', coalesce(c.driver_type, 'externe') = 'interne', 'distance_estimated', km is null,
    'pay', case when coalesce(c.driver_type, 'externe') = 'interne' then c.pay_per_delivery else (q->>'price')::int end,
    'need', case when coalesce(c.driver_type, 'externe') = 'interne' then 0 else (q->>'commission')::int end);
end $$;
revoke all on function public.market_delivery_quote(orders, couriers) from public, anon, authenticated;

-- Admin : confirmer une commande marketplace et l'envoyer aux livreurs
create or replace function public.admin_confirm_dispatch(_order uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare o orders;
begin
  perform public.admin_guard('admin_confirm_dispatch');
  select * into o from orders where id = _order for update;
  if o.id is null then raise exception 'Commande introuvable.'; end if;
  if o.status in ('Annulée', 'Livrée') then raise exception 'Cette commande est déjà %.', lower(o.status); end if;
  if o.dispatch_confirmed_at is not null then return jsonb_build_object('ok', true, 'already', true); end if;
  update orders set dispatch_confirmed_at = now(), dispatch_confirmed_by = auth.uid() where id = o.id;
  perform add_order_event(o.id, 'dispatch_confirmed', 'Commande confirmée par Amachia : envoyée aux livreurs');
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.admin_confirm_dispatch(uuid) from public, anon;
grant execute on function public.admin_confirm_dispatch(uuid) to authenticated;
insert into public.admin_fn_sections(fn, sections) values ('admin_confirm_dispatch', array['commandes'])
  on conflict (fn) do update set sections = excluded.sections;

-- Commission prélevée quand une livraison marketplace est terminée (livreurs externes)
create or replace function public.credit_on_delivery_delivered() returns trigger language plpgsql security definer set search_path = public as $$
declare c couriers; a uuid; p prime_pricing; b int; o orders;
begin
  if new.status <> 'delivered' or old.status = 'delivered' or new.courier_id is null or coalesce(new.commission, 0) <= 0 then return new; end if;
  select * into c from couriers where id = new.courier_id;
  a := public.credit_account_of(c);
  if a is null then return new; end if;
  select * into p from prime_pricing where id = 1;
  select * into o from orders where id = new.order_id;
  b := public.credit_tx(a, 'commission', -new.commission, null, new.order_id, null, c.id, 'Commission Amachia · commande ' || coalesce(o.order_number, ''));
  if b < p.credit_low_alert then
    insert into courier_feed (kind, courier_id, info)
    select 'credit', x.id, jsonb_build_object('balance', b, 'threshold', p.credit_low_alert, 'blocked', b <= 0)
    from couriers x where (x.id = c.id) or (c.network_kind = 'entreprise' and x.carrier_id = c.carrier_id and x.status = 'active');
  end if;
  return new;
exception when others then
  raise warning 'credit_on_delivery_delivered: %', sqlerrm;
  return new;
end $$;
drop trigger if exists credit_on_delivery_delivered on public.deliveries;
create trigger credit_on_delivery_delivered after update of status on public.deliveries for each row execute function public.credit_on_delivery_delivered();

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
  -- commande marketplace pas encore confirmée par l'admin (« Confirmer et envoyer aux livreurs »)
  if o.dispatch_confirmed_at is null then return null; end if;
  if c.id is null or c.status <> 'active' or c.availability = 'offline' then return null; end if;
  -- nouveau livreur : aucune commande pendant ses 2 premiers jours
  if not public.courier_ready(c) then return null; end if;
  -- 3 commandes en cours au maximum : plus de nouvelles commandes ni de notifications
  if public.courier_active_count(c.id) >= public.courier_max_active() then return null; end if;
  -- crédit insuffisant (externe) ou charge maximum atteinte : la commande ne lui est pas proposée
  if public.courier_take_block(c, (public.market_delivery_quote(o, c)->>'need')::int, 0) is not null then return null; end if;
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

CREATE OR REPLACE FUNCTION public.courier_requests()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare c couriers := current_courier();
begin
  if c.id is null then raise exception 'Compte livreur non activé.'; end if;
  if not public.courier_device_ok(c) then return '[]'::jsonb; end if;
  return coalesce((select jsonb_agg(x.j order by (x.j->>'pickup_km')::double precision nulls last, x.j->>'created_at' desc) from (
    select jsonb_build_object(
      'order_id', o.id, 'order_number', o.order_number, 'created_at', o.created_at,
      'customer_first_name', 'Client',
      'city', o.city, 'district', case when o.shipping_mode = 'agency' then null else o.district end,
      'shipping_mode', o.shipping_mode, 'agency_name', o.shipping_agency_name,
      'agency_depot', (select concat_ws(', ', a.depot_district, a.depot_city) from shipping_agencies a where a.id = o.shipping_agency_id),
      'payment_method', o.payment_method, 'total', o.total_fcfa,
      'to_collect', order_cod_due(o.total_fcfa, o.payment_method, o.prepaid_fcfa),
      'items_count', (select coalesce(sum(i.quantity), 0) from order_items i where i.order_id = o.id and i.seller_status <> 'cancelled'),
      'courier_pay', (public.market_delivery_quote(o, c)->>'pay')::int,
      'pickup', order_pickup(o.id) - 'seller_id',
      'pickup_km', e->'km', 'wave', e->'wave', 'exclusive_until', e->'exclusive_until') j
    from orders o cross join lateral (select dispatch_eligible(o, c) e) el
    where o.status not in ('Annulée', 'Livrée') and o.created_at > now() - interval '3 days' and coalesce(o.total_fcfa, 0) > 0
      and not exists (select 1 from deliveries d where d.order_id = o.id and d.status in ('assigned', 'picked_up', 'in_transit', 'delivered'))
      and el.e is not null
  ) x), '[]'::jsonb);
end $function$

;

CREATE OR REPLACE FUNCTION public.courier_accept(_order uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare c couriers := current_courier(); o orders; d deliveries; q jsonb; blk text;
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
  q := public.market_delivery_quote(o, c);
  blk := public.courier_take_block(c, (q->>'need')::int, 0);
  if blk is not null then raise exception '%', blk; end if;
  insert into deliveries (order_id, courier_id, carrier_id, courier_pay, status, commission, pricing)
  values (_order, c.id, c.carrier_id, (q->>'pay')::int, 'assigned', (q->>'need')::int, q)
  on conflict (order_id) do update set courier_id = excluded.courier_id, carrier_id = excluded.carrier_id, courier_pay = excluded.courier_pay,
    commission = excluded.commission, pricing = excluded.pricing,
    status = 'assigned', assigned_at = now(), picked_at = null, failed_at = null, updated_at = now()
  returning * into d;
  update couriers set availability = 'busy' where id = c.id and availability = 'available';
  perform add_order_event(_order, 'courier_assigned', 'Livreur affecté : ' || split_part(c.full_name, ' ', 1));
  perform courier_set_order_status(_order, 'preparing');
  return courier_order_json(o, d, true);
end $function$

;

CREATE OR REPLACE FUNCTION public.orders_courier_feed()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if tg_op = 'UPDATE' and coalesce(new.total_fcfa, 0) > 0 and new.status not in ('Annulée', 'Livrée')
     and (not new.cc_needs_confirm or new.cc_confirmed_at is not null)
     and new.dispatch_confirmed_at is not null
     and (coalesce(old.total_fcfa, 0) = 0 or (old.cc_confirmed_at is null and new.cc_confirmed_at is not null) or (old.dispatch_confirmed_at is null and new.dispatch_confirmed_at is not null))
     and not exists (select 1 from courier_feed f where f.order_id = new.id and f.kind = 'new_order') then
    insert into courier_feed (kind, order_id, city) values ('new_order', new.id, order_courier_city(new));
  elsif tg_op = 'UPDATE' and new.status = 'Annulée' and old.status is distinct from 'Annulée' then
    insert into courier_feed (kind, order_id, city, courier_id) values ('cancelled', new.id, order_courier_city(new), (select d.courier_id from deliveries d where d.order_id = new.id));
  end if;
  return new;
exception when others then return new;
end $function$

;

drop trigger if exists orders_courier_feed on public.orders;
create trigger orders_courier_feed after update of status, total_fcfa, cc_confirmed_at, dispatch_confirmed_at on public.orders for each row execute function public.orders_courier_feed();

-- liste admin : la date de confirmation (bouton « Confirmer et envoyer aux livreurs »)
CREATE OR REPLACE FUNCTION public.admin_orders(_filter text DEFAULT 'all'::text, _q text DEFAULT NULL::text, _limit integer DEFAULT 200)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  perform public.admin_guard('admin_orders');
  return coalesce((
    select jsonb_agg(x order by x->>'created_at' desc) from (
      select jsonb_build_object(
        'id', o.id, 'order_number', o.order_number, 'status', o.status, 'step', o.step, 'courier_lock', public.order_courier_lock(o.id), 'created_at', o.created_at,
        'customer', coalesce(o.full_name, p.full_name, 'Client'), 'email', coalesce(o.contact_email, p.email),
        'phone', coalesce(o.contact_phone, p.phone), 'city', o.city, 'district', o.district,
        'total', o.total_fcfa, 'discount', o.discount_fcfa, 'shipping', o.shipping_fee_fcfa, 'payment', o.payment_method,
        'channel', o.traffic_channel, 'gps', public.order_gps(o.address_details), 'address_details', o.address_details, 'admin_status', o.admin_status, 'dispatch_confirmed_at', o.dispatch_confirmed_at, 'admin_status_at', o.admin_status_at,
        'items', (select count(*) from order_items oi where oi.order_id = o.id),
        'image', (select pr.images ->> 0 from order_items oi join products pr on pr.id = oi.product_id
                  where oi.order_id = o.id order by oi.created_at, oi.id limit 1),
        'first_title', (select oi.product_title from order_items oi where oi.order_id = o.id order by oi.created_at, oi.id limit 1),
        'sellers', (select coalesce(jsonb_agg(distinct s.name), '[]'::jsonb) from order_items oi join sellers s on s.id = oi.seller_id where oi.order_id = o.id),
        'returns', (select count(*) from return_requests r where r.order_id = o.id),
        'courier', (select case when j is null then null else jsonb_build_object('name', j->>'name', 'code', j->>'code', 'photo_url', j->>'photo_url', 'delivery_status', j->>'delivery_status') end from public.order_courier_json(o.id) j),
        'validation_method', (select dl.validation_method from deliveries dl where dl.order_id = o.id and dl.validation_method is not null order by dl.validated_at desc limit 1)
      ) x
      from orders o left join profiles p on p.id = o.user_id
      where (_filter = 'all'
          or (_filter = 'cancelled' and o.status = 'Annulée')
          or (_filter = 'active' and o.status not in ('Annulée', 'Livrée'))
          or (_filter = 'delivered' and o.status = 'Livrée'))
        and (_q is null or _q = '' or o.order_number ilike '%' || _q || '%' or coalesce(o.full_name, p.full_name, '') ilike '%' || _q || '%' or coalesce(o.city, '') ilike '%' || _q || '%')
      order by o.created_at desc
      limit greatest(1, least(coalesce(_limit, 200), 500))
    ) t
  ), '[]'::jsonb);
end $function$

;
