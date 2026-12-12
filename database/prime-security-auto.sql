-- =====================================================================
-- Validation automatique des colis de valeur (aucune validation par l'admin)
-- + mode Lancement assoupli. Migration additive (fonctions remplacées).
-- • Lancement : aucun plafond de valeur ; seuils de niveaux allégés (25 % des
--   courses, 2 notes minimum, note -0,3, réussite -5 points).
-- • Croissance / Maturité : colis proposé d'abord aux livreurs dont le plafond suffit,
--   puis automatiquement au livreur suivant disponible si aucun ne convient.
-- =====================================================================
update public.security_settings set launch_course_factor = 0.25 where id = 1 and launch_course_factor > 0.25;
CREATE OR REPLACE FUNCTION public.courier_reputation(_courier uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare c couriers; s security_settings; mode text; ok int := 0; ko int := 0; done_total int; avg_note numeric; n_notes int; punct numeric;
  incidents int; score numeric; lv jsonb; best jsonb; cf numeric; cap int; x jsonb;
begin
  select * into c from couriers where id = _courier;
  if c.id is null then return null; end if;
  select * into s from security_settings where id = 1;
  -- 50 dernières courses terminées (livrées ou en échec)
  with last50 as (
    (select (d.status = 'delivered') good, coalesce(d.delivered_at, d.failed_at, d.updated_at) at from deliveries d where d.courier_id = c.id and d.status in ('delivered', 'failed'))
    union all
    (select (r.status = 'livre') good, coalesce(r.delivered_at, r.cancelled_at) at from delivery_requests r
       where r.courier_id = c.id and (r.status = 'livre' or (r.status = 'annule' and r.accepted_at is not null and r.cancelled_by is distinct from 'expediteur')))
    order by at desc nulls last limit 50)
  select count(*) filter (where good), count(*) filter (where not good) into ok, ko from last50;
  done_total := (select count(*) from deliveries where courier_id = c.id and status = 'delivered') + (select count(*) from delivery_requests where courier_id = c.id and status = 'livre');
  select avg(stars), count(*), avg(punctuality) into avg_note, n_notes, punct from (select stars, punctuality from driver_ratings where courier_id = c.id order by created_at desc limit 50) t;
  incidents := (select count(*) from courier_incidents i where i.courier_id = c.id and i.created_at > now() - interval '90 days' and i.status in ('confirme', 'fonde', 'confirmed'));
  score := 55 * (coalesce(avg_note, 4.0) / 5) + 30 * (case when ok + ko = 0 then 1 else ok::numeric / (ok + ko) end) + 15 * (coalesce(punct, 4.5) / 5) - 15 * incidents;
  score := greatest(0, least(100, round(score)));
  mode := public.security_city_mode(c.city);
  cf := case mode when 'lancement' then s.launch_course_factor when 'croissance' then s.growth_course_factor else 1 end;
  -- niveau le plus élevé dont toutes les conditions sont réunies
  best := s.levels->0;
  for x in select * from jsonb_array_elements(s.levels) loop
    if (x->>'level')::int = 1 then continue; end if;
    exit when done_total < ceil((x->>'courses')::numeric * cf)
      or coalesce(n_notes, 0) < case when mode = 'lancement' then least(s.min_ratings, 2) else s.min_ratings end
      or coalesce(avg_note, 0) < (x->>'note')::numeric - case when mode = 'lancement' then 0.3 else 0 end
      or (case when ok + ko = 0 then 0 else ok::numeric / (ok + ko) end) < (x->>'success')::numeric - case when mode = 'lancement' then 0.05 else 0 end
      or (x ? 'no_incident_days' and incidents > 0);
    best := x;
  end loop;
  -- plafond : selon le niveau et le mode de la ville, jamais au-delà du plafond global
  cap := nullif(best->>'cap', '')::int;
  -- Lancement : aucun plafond (tout livreur vérifié prend les colis) ; Croissance : plafonds élargis ; Maturité : grille complète
  if mode = 'lancement' then cap := null;
  elsif mode = 'croissance' then cap := round(cap * s.growth_cap_factor)::int;
  end if;
  return jsonb_build_object('score', score, 'level', (best->>'level')::int, 'level_name', best->>'name', 'cap', cap, 'mode', mode,
    'global_cap', s.global_cap, 'courses', done_total, 'recent_ok', ok, 'recent_failed', ko,
    'success_rate', case when ok + ko = 0 then null else round(ok::numeric / (ok + ko), 3) end,
    'avg_note', round(avg_note, 2), 'ratings', coalesce(n_notes, 0), 'punctuality', round(punct, 2), 'incidents_90d', incidents);
end $function$

;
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
  -- valeur de la commande : plafond global de la plateforme et plafond du livreur (sauf validation manuelle de l'admin)

  if c.city is not null and lower(order_courier_city(o)) <> lower(c.city) then return null; end if;
  if exists (select 1 from courier_declines x where x.order_id = o.id and x.courier_id = c.id) then return null; end if;
  age := extract(epoch from now() - coalesce((select min(f.created_at) from courier_feed f where f.order_id = o.id and f.kind = 'new_order'), o.created_at));
  -- plafond de valeur (validation automatique) : réservé d'abord aux livreurs assez expérimentés,
  -- puis ouvert à tous les livreurs vérifiés au bout de 2 minutes : aucune validation manuelle
  if age < 120 and coalesce(o.total_fcfa, 0) > coalesce(public.courier_cap(c.id), 2147483647) then return null; end if;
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
CREATE OR REPLACE FUNCTION public.net_request_create(_p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare uid uuid := auth.uid(); sp text := public.net_phone9(_p->>'sender_phone'); rp text := public.net_phone9(_p->>'recipient_phone');
  pk cm_districts; dp cm_districts; sz text := coalesce(_p->>'parcel_size', 'petit'); sched timestamptz; code text; rid uuid; o record; tar uuid := nullif(_p->>'tariff_id', '')::uuid;
begin
  if uid is null then raise exception 'Confirmez d''abord votre adresse e-mail.'; end if;
  perform public.net_throttle('request_create', 10, interval '1 hour');
  if coalesce((_p->>'consent')::boolean, false) is not true then raise exception 'Vous devez accepter le traitement des données de l''envoi.'; end if;
  if length(btrim(coalesce(_p->>'sender_name', ''))) < 2 then raise exception 'Indiquez votre nom.'; end if;
  if sp !~ '^6\d{8}$' then raise exception 'Votre numéro de téléphone est invalide (9 chiffres, commence par 6).'; end if;
  if length(btrim(coalesce(_p->>'recipient_name', ''))) < 2 then raise exception 'Indiquez le nom du destinataire.'; end if;
  if rp !~ '^6\d{8}$' then raise exception 'Le numéro du destinataire est invalide (9 chiffres, commence par 6).'; end if;
  select * into pk from cm_districts where id = (_p->>'pickup_district_id')::bigint and is_active;
  select * into dp from cm_districts where id = (_p->>'dropoff_district_id')::bigint and is_active;
  if pk.id is null or dp.id is null then raise exception 'Choisissez les quartiers d''enlèvement et de livraison dans la liste.'; end if;
  if lower(pk.city) <> lower(dp.city) then raise exception 'L''enlèvement et la livraison doivent être dans la même ville.'; end if;
  -- position GPS partagée : le repère de l'enlèvement devient facultatif
  if nullif(_p->>'pickup_lat', '') is not null and length(btrim(coalesce(_p->>'pickup_address', ''))) < 3 then
    _p := _p || jsonb_build_object('pickup_address', 'Position GPS partagée par l''expéditeur');
  end if;
  if nullif(_p->>'parcel_photo', '') is not null and (_p->>'parcel_photo') not like uid::text || '/%' then raise exception 'Photo du colis invalide : renvoyez-la.'; end if;
  if length(btrim(coalesce(_p->>'pickup_address', ''))) < 3 or length(btrim(coalesce(_p->>'dropoff_address', ''))) < 3 then raise exception 'Précisez les adresses (repère, rue, immeuble…).'; end if;
  if sz not in ('petit', 'moyen', 'volumineux') then raise exception 'Type de colis invalide.'; end if;
  if length(btrim(coalesce(_p->>'parcel_description', ''))) < 2 then raise exception 'Précisez de quel genre de colis il s''agit (chaussures, téléphone, cosmétiques…).'; end if;
  if nullif(_p->>'pickup_lat', '') is not null and (((_p->>'pickup_lat')::float8) not between 1.5 and 13.5 or ((_p->>'pickup_lng')::float8) not between 8 and 16.5) then
    raise exception 'Position hors du Cameroun : réessayez le partage de position.';
  end if;
  if nullif(regexp_replace(coalesce(_p->>'declared_value', ''), '\D', '', 'g'), '') is null then raise exception 'Indiquez la valeur approximative du colis (en FCFA).'; end if;
  if coalesce(_p->>'payment_method', '') not in ('especes_expediteur', 'especes_destinataire', 'momo_livreur') then raise exception 'Choisissez le mode de paiement.'; end if;
  if nullif(_p->>'scheduled_at', '') is not null then
    sched := (_p->>'scheduled_at')::timestamptz;
    if sched < now() + interval '30 minutes' then raise exception 'Une livraison programmée doit être prévue au moins 30 minutes à l''avance.'; end if;
    if sched > now() + interval '14 days' then raise exception 'Une livraison peut être programmée jusqu''à 14 jours à l''avance.'; end if;
  end if;
  -- prix calculé ici : offre choisie (si elle est toujours valable) ou la moins chère, sinon prix Amachia du quartier
  select * into o from public.net_request_offers_raw(pk.id, dp.id, sz, '{}',
      coalesce(nullif(_p->>'pickup_lat', '')::float8, case when nullif(_p->>'approx_lat', '')::float8 between 1.5 and 13.5 then (_p->>'approx_lat')::float8 end),
      coalesce(nullif(_p->>'pickup_lng', '')::float8, case when nullif(_p->>'approx_lng', '')::float8 between 8 and 16.5 then (_p->>'approx_lng')::float8 end)) x
    where tar is null or x.tariff_id = tar order by x.distance_km nulls last, x.price, x.covers_pickup desc, x.done desc limit 1;
  if tar is not null and o.tariff_id is null then raise exception 'Ce livreur n''est plus disponible : choisissez une autre offre.'; end if;
  loop
    code := 'AP-' || upper(substr(translate(encode(extensions.gen_random_bytes(6), 'base64'), '+/=0O1Il', ''), 1, 6));
    exit when length(code) = 9 and not exists (select 1 from delivery_requests where tracking_code = code);
  end loop;
  insert into delivery_requests (tracking_code, sender_user_id, sender_name, sender_phone, recipient_name, recipient_phone,
    pickup_district_id, pickup_address, dropoff_district_id, dropoff_address, parcel_size, parcel_description, scheduled_at, note,
    payment_method, mode, price, consent_at, pickup_lat, pickup_lng, pickup_loc_at, pickup_accuracy)
  values (code, uid, left(btrim(_p->>'sender_name'), 80), sp, left(btrim(_p->>'recipient_name'), 80), rp,
    pk.id, left(btrim(_p->>'pickup_address'), 300), dp.id, left(btrim(_p->>'dropoff_address'), 300), sz, nullif(left(btrim(coalesce(_p->>'parcel_description', '')), 200), ''),
    sched, nullif(left(btrim(coalesce(_p->>'note', '')), 300), ''), _p->>'payment_method', case when tar is null then 'auto' else 'manuel' end,
    coalesce(o.price, public.net_default_fee(dp.id)), now(),
    nullif(_p->>'pickup_lat', '')::float8, nullif(_p->>'pickup_lng', '')::float8, case when nullif(_p->>'pickup_lat', '') is not null then now() end, nullif(_p->>'pickup_accuracy', '')::numeric::int)
  returning id into rid;
  -- valeur déclarée : au-delà du plafond global, validation par Amachia Prime avant l'envoi aux livreurs
  update delivery_requests set declared_value = least(regexp_replace(_p->>'declared_value', '\D', '', 'g')::bigint, 2000000000)::int,
    value_review = false
  where id = rid;
  if nullif(_p->>'parcel_photo', '') is not null then update delivery_requests set parcel_photo = left(_p->>'parcel_photo', 300) where id = rid; end if;
  perform public.net_req_event(rid, 'en_attente', 'Demande créée');
  if (select value_review from delivery_requests where id = rid) then
    perform public.net_req_event(rid, 'en_attente', 'Colis de valeur : vérification par l''équipe Amachia Prime avant l''envoi au livreur');
  else
    perform public.net_request_assign(rid, o.tariff_id);
  end if;
  return jsonb_build_object('tracking_code', code, 'price', coalesce(o.price, public.net_default_fee(dp.id)), 'distance_km', o.distance_km, 'eta_min', o.eta_min);
end $function$

;
CREATE OR REPLACE FUNCTION public.net_request_assign(_req uuid, _tariff uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare r delivery_requests; o record; cc couriers; tries int := 0; capped boolean := true; skipped uuid[] := '{}';
begin
  select * into r from delivery_requests where id = _req for update;
  if r.id is null or r.status <> 'en_attente' then return; end if;
  -- colis de valeur pas encore validé par l'administration : pas d'attribution
  loop
    tries := tries + 1;
    exit when tries > 20;
    select * into o from public.net_request_offers_raw(r.pickup_district_id, r.dropoff_district_id, r.parcel_size, r.tried || skipped, r.pickup_lat, r.pickup_lng) x
      where (_tariff is null or tries > 1 or x.tariff_id = _tariff)
      order by x.distance_km nulls last, x.price, x.covers_pickup desc, x.done desc limit 1;
    -- plus d'offre en respectant les plafonds : second passage automatique sans plafond (aucune validation manuelle)
    if o.tariff_id is null and capped and cardinality(skipped) > 0 then
      capped := false; skipped := '{}'; continue;
    end if;
    if o.tariff_id is null then
      update delivery_requests set tariff_id = null, courier_id = null, carrier_id = null, respond_before = null, updated_at = now() where id = r.id;
      perform public.net_req_event(r.id, 'en_attente', 'Recherche d''un livreur par l''équipe Amachia Prime');
      return;
    end if;
    -- livreur indépendant dont le plafond de valeur est trop bas : offre suivante
    if capped and o.carrier_id is null and r.value_approved_at is null and coalesce(r.declared_value, 0) > coalesce(public.courier_cap(o.courier_id), 2147483647) then
      skipped := skipped || o.courier_id;
      continue;
    end if;
    if o.carrier_id is null then
      update delivery_requests set tariff_id = o.tariff_id, courier_id = o.courier_id, carrier_id = null,
        respond_before = now() + interval '10 minutes', tried = tried || o.courier_id, updated_at = now() where id = r.id;
      perform public.net_req_event(r.id, 'en_attente', 'Demande envoyée à ' || o.name || coalesce(' (à ' || o.distance_km::text || ' km)', ''));
      return;
    end if;
    -- offre d'une entreprise : directement à son livreur actif le plus proche du colis (pas encore sollicité pour cet envoi)
    select c.* into cc from couriers c left join lateral public.net_courier_pos(c) p on true
    where c.carrier_id = o.carrier_id and public.courier_ready(c) and not c.company_disabled and c.user_id is not null
      and (not capped or r.value_approved_at is not null or coalesce(r.declared_value, 0) <= coalesce(public.courier_cap(c.id), 2147483647))
      and c.availability <> 'offline' and not (c.id = any(r.tried))
      and not (r.parcel_size = 'volumineux' and c.vehicle_type in ('velo', 'pied'))
    order by public.net_km(r.pickup_lat, r.pickup_lng, p.lat, p.lng) nulls last, c.last_seen_at desc nulls last limit 1;
    if cc.id is not null then
      update delivery_requests set tariff_id = o.tariff_id, courier_id = cc.id, carrier_id = o.carrier_id,
        respond_before = now() + interval '10 minutes', tried = tried || cc.id, updated_at = now() where id = r.id;
      perform public.net_req_event(r.id, 'en_attente', 'Demande envoyée à ' || split_part(cc.full_name, ' ', 1) || ' (' || o.name || ')');
      return;
    end if;
    -- aucun livreur disponible dans cette entreprise : on passe à l'offre suivante
    if capped then skipped := skipped || o.carrier_id;
    else update delivery_requests set tried = tried || o.carrier_id where id = r.id returning * into r; end if;
  end loop;
end $function$

;
-- envois Prime déjà en attente de validation : validés automatiquement et attribués
do $$ declare x record; begin
  for x in select id from delivery_requests where value_review and value_approved_at is null and status = 'en_attente' loop
    update delivery_requests set value_review = false where id = x.id;
    perform public.net_request_assign(x.id);
  end loop;
end $$;
