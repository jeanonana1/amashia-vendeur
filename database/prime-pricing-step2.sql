-- MODÈLE ÉCONOMIQUE — Étape 2 : commandes Prime au prix Amachia (poids obligatoire, colis fragile, destination sur la carte),
-- livreurs et entreprises : seulement les quartiers couverts (plus de prix personnalisés). Additif : les anciens prix restent enregistrés.

-- Un quartier couvert est visible même sans prix (le prix est fixé par Amachia)
create or replace function public.net_tariff_live(t delivery_tariffs)
 returns boolean language sql stable security definer set search_path to 'public' as $function$
  select t.is_active and not t.admin_suspended and (
    (t.courier_id is not null and exists (select 1 from couriers c where c.id = t.courier_id and c.network_status = 'actif' and c.status = 'active' and c.availability <> 'offline'))
    or (t.carrier_id is not null and exists (select 1 from carriers k where k.id = t.carrier_id and k.network_status = 'actif' and k.is_active)
        and exists (select 1 from couriers c where c.carrier_id = t.carrier_id and c.status = 'active' and not c.company_disabled))
  )
$function$;

-- Ajouter / masquer un quartier couvert (sans toucher au prix enregistré)
create or replace function public.net_set_coverage(_district bigint, _active boolean default true)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers := public.net_my_courier(); k carriers := public.net_my_carrier(); d cm_districts; t delivery_tariffs;
begin
  if c.id is null and k.id is null then raise exception 'Compte introuvable.'; end if;
  perform public.net_throttle('tariff', 300, interval '10 minutes');
  select * into d from cm_districts where id = _district and is_active;
  if d.id is null then raise exception 'Quartier inconnu : choisissez-le dans la liste.'; end if;
  if c.id is not null then
    insert into delivery_tariffs (courier_id, district_id, price, is_active) values (c.id, d.id, public.net_default_fee(d.id), coalesce(_active, true))
    on conflict (courier_id, district_id) where courier_id is not null do update set is_active = excluded.is_active, updated_at = now() returning * into t;
  else
    insert into delivery_tariffs (carrier_id, district_id, price, is_active) values (k.id, d.id, public.net_default_fee(d.id), coalesce(_active, true))
    on conflict (carrier_id, district_id) where carrier_id is not null do update set is_active = excluded.is_active, updated_at = now() returning * into t;
  end if;
  return jsonb_build_object('id', t.id, 'is_active', t.is_active);
end $$;
revoke all on function public.net_set_coverage(bigint, boolean) from public, anon;
grant execute on function public.net_set_coverage(bigint, boolean) to authenticated;

-- Devis du formulaire : prix Amachia pour le choix automatique et pour chaque livreur disponible
create or replace function public.net_request_quote(_p jsonb)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare pk cm_districts; dp cm_districts; pp prime_pricing; plat float8; plng float8; dlat float8; dlng float8; dist numeric; sz text := coalesce(_p->>'parcel_size', 'petit');
  fr boolean := coalesce((_p->>'fragile')::boolean, false); offers jsonb; w numeric;
begin
  select * into pp from prime_pricing where id = 1;
  select * into pk from cm_districts where id = nullif(_p->>'pickup_district_id', '')::bigint and is_active;
  select * into dp from cm_districts where id = nullif(_p->>'dropoff_district_id', '')::bigint and is_active;
  if pk.id is null or dp.id is null then raise exception 'Choisissez les quartiers dans la liste.'; end if;
  if sz not in ('petit', 'moyen', 'volumineux') then raise exception 'Type de colis invalide.'; end if;
  w := nullif(replace(coalesce(_p->>'weight_kg', ''), ',', '.'), '')::numeric;
  if w is not null and w > pp.max_parcel_kg then raise exception 'Colis trop lourd : % kg au maximum par colis.', pp.max_parcel_kg; end if;
  plat := coalesce(nullif(_p->>'pickup_lat', '')::float8, pk.lat); plng := coalesce(nullif(_p->>'pickup_lng', '')::float8, pk.lng);
  dlat := coalesce(nullif(_p->>'dropoff_lat', '')::float8, dp.lat); dlng := coalesce(nullif(_p->>'dropoff_lng', '')::float8, dp.lng);
  if plat is not null and dlat is not null then dist := public.geo_km(plat, plng, dlat, dlng)::numeric * pp.road_factor; end if;
  select coalesce(jsonb_agg(jsonb_build_object('id', o.tariff_id, 'name', o.name, 'kind', o.kind, 'transport', o.transport, 'logo', o.logo, 'done', o.done,
      'covers_pickup', o.covers_pickup, 'distance_km', o.distance_km, 'eta_min', o.eta_min,
      'quote', public.prime_price_calc(coalesce(dist, 3), sz, fr, 'moto'::text, false, case when o.distance_km is not null then (o.distance_km::numeric * pp.road_factor) end))
      order by o.distance_km nulls last, o.done desc), '[]'::jsonb)
    into offers
  from public.net_request_offers_raw(pk.id, dp.id, sz, '{}', plat, plng) o;
  return jsonb_build_object('offers', offers, 'distance_km', round(coalesce(dist, 3), 1), 'distance_estimated', dist is null,
    'quote', coalesce(offers->0->'quote', public.prime_price_calc(coalesce(dist, 3), sz, fr, 'moto'::text, false, null)),
    'max_parcel_kg', pp.max_parcel_kg, 'fragile_pct', pp.fragile_pct, 'service_fee_pct', pp.service_fee_pct);
end $$;
grant execute on function public.net_request_quote(jsonb) to anon, authenticated;

CREATE OR REPLACE FUNCTION public.net_request_create(_p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare uid uuid := auth.uid(); sp text := public.net_phone9(_p->>'sender_phone'); rp text := public.net_phone9(_p->>'recipient_phone');
  pk cm_districts; dp cm_districts; sz text := coalesce(_p->>'parcel_size', 'petit'); sched timestamptz; code text; rid uuid; o record; tar uuid := nullif(_p->>'tariff_id', '')::uuid;
  w numeric; fr boolean := coalesce((_p->>'fragile')::boolean, false); pp prime_pricing; plat float8; plng float8; dlat float8; dlng float8; dist numeric; q jsonb;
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
  select * into pp from prime_pricing where id = 1;
  w := nullif(replace(coalesce(_p->>'weight_kg', ''), ',', '.'), '')::numeric;
  if w is null or w <= 0 then raise exception 'Indiquez le poids du colis (exact ou estimé, en kg).'; end if;
  if w > pp.max_parcel_kg then raise exception 'Colis trop lourd : % kg au maximum par colis.', pp.max_parcel_kg; end if;
  if nullif(_p->>'dropoff_lat', '') is not null and (((_p->>'dropoff_lat')::float8) not between 1.5 and 13.5 or ((_p->>'dropoff_lng')::float8) not between 8 and 16.5) then
    raise exception 'Position de livraison hors du Cameroun : replacez le point sur la carte.';
  end if;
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
  -- prix fixé par Amachia (moteur de prix) : distance de la course + options + supplément si le livreur est loin du retrait
  plat := coalesce(nullif(_p->>'pickup_lat', '')::float8, case when nullif(_p->>'approx_lat', '')::float8 between 1.5 and 13.5 then (_p->>'approx_lat')::float8 end, pk.lat);
  plng := coalesce(nullif(_p->>'pickup_lng', '')::float8, case when nullif(_p->>'approx_lng', '')::float8 between 8 and 16.5 then (_p->>'approx_lng')::float8 end, pk.lng);
  dlat := coalesce(nullif(_p->>'dropoff_lat', '')::float8, case when nullif(_p->>'dropoff_approx_lat', '')::float8 between 1.5 and 13.5 then (_p->>'dropoff_approx_lat')::float8 end, dp.lat);
  dlng := coalesce(nullif(_p->>'dropoff_lng', '')::float8, case when nullif(_p->>'dropoff_approx_lng', '')::float8 between 8 and 16.5 then (_p->>'dropoff_approx_lng')::float8 end, dp.lng);
  if plat is not null and dlat is not null then dist := public.geo_km(plat, plng, dlat, dlng)::numeric * pp.road_factor; end if;
  q := public.prime_price_calc(coalesce(dist, 3), sz, fr, 'moto'::text, false, case when o.distance_km is not null then (o.distance_km::numeric * pp.road_factor) end);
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
    (q->>'total')::int, now(),
    nullif(_p->>'pickup_lat', '')::float8, nullif(_p->>'pickup_lng', '')::float8, case when nullif(_p->>'pickup_lat', '') is not null then now() end, nullif(_p->>'pickup_accuracy', '')::numeric::int)
  returning id into rid;
  update delivery_requests set weight_kg = w, weight_estimated = coalesce((_p->>'weight_estimated')::boolean, true), fragile = fr, vehicle = 'moto', express = false,
    dropoff_lat = nullif(_p->>'dropoff_lat', '')::float8, dropoff_lng = nullif(_p->>'dropoff_lng', '')::float8, distance_km = round(coalesce(dist, 3), 2),
    price_base = (q->>'base')::int, surge = (q->>'surge')::int, service_fee = (q->>'service_fee')::int, total_price = (q->>'total')::int,
    commission = (q->>'commission')::int, courier_amount = (q->>'courier_amount')::int, pricing = q || jsonb_build_object('distance_estimated', dist is null)
  where id = rid;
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
  return jsonb_build_object('tracking_code', code, 'price', (q->>'total')::int, 'quote', q, 'distance_km', o.distance_km, 'eta_min', o.eta_min);
end $function$

;

-- détail de la course (poids, fragile, point de livraison, prix Amachia) pour l'expéditeur et le livreur
CREATE OR REPLACE FUNCTION public.net_request_json(r delivery_requests, _full boolean)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select jsonb_build_object('tracking_code', r.tracking_code, 'status', r.status, 'price', r.price, 'parcel_size', r.parcel_size, 'weight_kg', r.weight_kg, 'weight_estimated', r.weight_estimated, 'fragile', r.fragile,
    'dropoff_lat', r.dropoff_lat, 'dropoff_lng', r.dropoff_lng, 'distance_km', r.distance_km, 'pricing', case when r.price_base is not null then jsonb_build_object('base', r.price_base, 'surge', r.surge, 'service_fee', r.service_fee, 'total', r.total_price, 'commission', r.commission, 'courier_amount', r.courier_amount) end,
    'pickup_district', pk.name, 'dropoff_district', dp.name, 'city', dp.city, 'scheduled_at', r.scheduled_at, 'created_at', r.created_at,
    'accepted_at', r.accepted_at, 'picked_at', r.picked_at, 'delivered_at', r.delivered_at, 'cancelled_at', r.cancelled_at, 'cancel_reason', r.cancel_reason,
    'payment_method', r.payment_method, 'waiting_amachia', r.status = 'en_attente' and r.courier_id is null and r.carrier_id is null,
    'provider', case when r.status in ('accepte', 'en_route', 'livre') then jsonb_build_object(
        'name', coalesce(k.name, split_part(c.full_name, ' ', 1)), 'courier', case when r.carrier_id is not null then split_part(c.full_name, ' ', 1) end,
        'transport', c.vehicle_type, 'photo', coalesce(c.photo_url, k.logo_url),
        'courier_photo', c.photo_url, 'company', k.name, 'company_logo', k.logo_url,
        'kind', case when r.carrier_id is not null then 'entreprise' else 'independant' end,
        'full_name', case when _full then c.full_name else split_part(c.full_name, ' ', 1) end,
        'courier_code', case when _full then c.courier_code end, 'plate', c.vehicle_plate,
        'phone', case when _full and r.status in ('accepte', 'en_route') then c.phone end,
        'distance_km', case when r.status = 'accepte' then round(public.net_km(r.pickup_lat, r.pickup_lng, cp.lat, cp.lng)::numeric, 1) end,
        'eta_min', case when r.status = 'accepte' then public.net_eta_min(public.net_km(r.pickup_lat, r.pickup_lng, cp.lat, cp.lng), c.vehicle_type) end)
      -- approche en temps réel : position du livreur, seulement pour l'expéditeur et le livreur, seulement pendant l'approche
      || case when _full and r.status = 'accepte' and c.last_loc_at > now() - interval '15 minutes' then
           jsonb_build_object('live_lat', round(c.last_lat::numeric, 5), 'live_lng', round(c.last_lng::numeric, 5), 'live_at', c.last_loc_at) else '{}'::jsonb end end,
    'location_shared', r.pickup_lat is not null,
    'events', (select jsonb_agg(jsonb_build_object('status', e.status, 'label', e.label, 'at', e.at) order by e.at) from delivery_request_events e where e.request_id = r.id))
    || case when _full then jsonb_build_object('sender_name', r.sender_name, 'recipient_name', r.recipient_name, 'recipient_phone', r.recipient_phone,
         'pickup_address', r.pickup_address, 'pickup_lat', r.pickup_lat, 'pickup_lng', r.pickup_lng, 'pickup_loc_at', r.pickup_loc_at, 'dropoff_address', r.dropoff_address, 'parcel_description', r.parcel_description, 'parcel_photo', r.parcel_photo, 'note', r.note,
         'handover', jsonb_build_object('required', r.handover_required, 'status', r.pickup_status,
            'verified_at', r.pickup_verified_at, 'verified_method', r.pickup_verified_method, 'confirmed_at', r.pickup_confirmed_at,
            'alert_kind', case when r.pickup_alert_at > now() - interval '2 hours' then r.pickup_alert_kind end,
            'alert_at', case when r.pickup_alert_at > now() - interval '2 hours' then r.pickup_alert_at end,
            'codes_active', r.pickup_codes_exp > now(), 'proof_photo', r.pickup_proof_photo is not null),
         'delivery', jsonb_build_object('status', r.delivery_status, 'high_value', r.high_value, 'link_ready', r.recipient_token is not null,
            'verified_at', r.delivery_verified_at,
            'alert_kind', case when r.delivery_alert_at > now() - interval '2 hours' then r.delivery_alert_kind end)) else '{}'::jsonb end
  from cm_districts pk
  join cm_districts dp on dp.id = r.dropoff_district_id
  left join couriers c on c.id = r.courier_id
  left join carriers k on k.id = r.carrier_id
  left join lateral (select * from public.net_courier_pos(c)) cp on true
  where pk.id = r.pickup_district_id
$function$

;
