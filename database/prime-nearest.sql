-- =====================================================================
-- Amachia Prime v3 : livreur le plus proche de l'expéditeur
--  * position de l'expéditeur (point d'enlèvement) partagée en direct ;
--  * distance + délai estimé du livreur le plus proche ; attribution au plus proche ;
--  * nombre de livreurs (inscrits / actifs) par ville ;
--  * nature du colis obligatoire.
-- Additif.
-- =====================================================================

alter table public.delivery_requests
  add column if not exists pickup_lat double precision,
  add column if not exists pickup_lng double precision,
  add column if not exists pickup_loc_at timestamptz,
  add column if not exists pickup_accuracy integer;

-- distance à vol d'oiseau (km)
create or replace function public.net_km(_lat1 double precision, _lng1 double precision, _lat2 double precision, _lng2 double precision)
returns double precision language sql immutable as $$
  select case when _lat1 is null or _lng1 is null or _lat2 is null or _lng2 is null then null else
    6371 * 2 * asin(sqrt(power(sin(radians(_lat2 - _lat1) / 2), 2) + cos(radians(_lat1)) * cos(radians(_lat2)) * power(sin(radians(_lng2 - _lng1) / 2), 2))) end
$$;

-- délai estimé d'arrivée (minutes) : distance routière ≈ 1,35 × vol d'oiseau, vitesse urbaine selon le moyen de transport
create or replace function public.net_eta_min(_km double precision, _transport text)
returns int language sql immutable as $$
  select case when _km is null then null else
    greatest(3, round(_km * 1.35 / (case _transport when 'pied' then 5 when 'velo' then 12 when 'voiture' then 20 else 25 end) * 60)::int + 3) end
$$;

-- position d'un livreur exploitable : envoyée il y a moins de 3 heures
create or replace function public.net_courier_pos(c public.couriers)
returns table (lat double precision, lng double precision) language sql stable as $$
  select c.last_lat, c.last_lng where c.last_lat is not null and c.last_loc_at > now() - interval '3 hours'
$$;

-- le livreur (indépendant) envoie sa position depuis son espace quand il est disponible
create or replace function public.net_update_my_location(_lat double precision, _lng double precision)
returns void language plpgsql security definer set search_path = public as $$
declare c couriers := public.net_my_courier();
begin
  if c.id is null then return; end if;
  if _lat not between 1.5 and 13.5 or _lng not between 8 and 16.5 then return; end if; -- Cameroun
  update couriers set last_lat = _lat, last_lng = _lng, last_loc_at = now(), last_seen_at = now() where id = c.id;
end $$;
revoke execute on function public.net_update_my_location(double precision, double precision) from public, anon;
grant execute on function public.net_update_my_location(double precision, double precision) to authenticated;

-- ---------------------------------------------------------------------
-- Offres avec distance : pour une entreprise, son livreur actif le plus proche
-- ---------------------------------------------------------------------
drop function if exists public.net_request_offers_raw(bigint, bigint, text, uuid[]);
create or replace function public.net_request_offers_raw(_pickup bigint, _dropoff bigint, _size text, _exclude uuid[] default '{}',
  _lat double precision default null, _lng double precision default null)
returns table (tariff_id uuid, courier_id uuid, carrier_id uuid, price int, covers_pickup boolean, name text, kind text, transport text, logo text, done bigint,
  distance_km double precision, eta_min int)
language sql stable security definer set search_path = public as $$
  select t.id, t.courier_id, t.carrier_id, public.net_effective_price(t.price, d.tariff_cap),
    exists (select 1 from delivery_tariffs p where p.district_id = _pickup and public.net_tariff_live(p)
            and ((t.courier_id is not null and p.courier_id = t.courier_id) or (t.carrier_id is not null and p.carrier_id = t.carrier_id))),
    coalesce(k.name, split_part(c.full_name, ' ', 1) || coalesce(' ' || left(nullif(split_part(c.full_name, ' ', 2), ''), 1) || '.', '')),
    case when t.courier_id is not null then 'independant' else 'entreprise' end,
    coalesce(c.vehicle_type, near.vehicle_type), coalesce(k.logo_url, c.photo_url),
    (select count(*) from deliveries x where x.status = 'delivered' and ((t.courier_id is not null and x.courier_id = t.courier_id) or (t.carrier_id is not null and x.carrier_id = t.carrier_id)))
      + (select count(*) from delivery_requests y where y.status = 'livre' and ((t.courier_id is not null and y.courier_id = t.courier_id) or (t.carrier_id is not null and y.carrier_id = t.carrier_id))),
    round(coalesce(public.net_km(_lat, _lng, cpos.lat, cpos.lng), near.km)::numeric, 1)::double precision,
    public.net_eta_min(coalesce(public.net_km(_lat, _lng, cpos.lat, cpos.lng), near.km), coalesce(c.vehicle_type, near.vehicle_type))
  from delivery_tariffs t
  join cm_districts d on d.id = t.district_id
  left join couriers c on c.id = t.courier_id
  left join carriers k on k.id = t.carrier_id
  left join lateral (select * from public.net_courier_pos(c)) cpos on t.courier_id is not null
  left join lateral (
    select public.net_km(_lat, _lng, p.lat, p.lng) km, cc.vehicle_type
    from couriers cc cross join lateral public.net_courier_pos(cc) p
    where t.carrier_id is not null and cc.carrier_id = t.carrier_id and cc.status = 'active' and not cc.company_disabled and cc.availability <> 'offline'
      and not (_size = 'volumineux' and cc.vehicle_type in ('velo', 'pied'))
    order by public.net_km(_lat, _lng, p.lat, p.lng) nulls last limit 1
  ) near on true
  where t.district_id = _dropoff and public.net_tariff_live(t)
    and not (coalesce(t.courier_id, t.carrier_id) = any(coalesce(_exclude, '{}')))
    and not (_size = 'volumineux' and t.courier_id is not null and c.vehicle_type in ('velo', 'pied'))
$$;
revoke execute on function public.net_request_offers_raw(bigint, bigint, text, uuid[], double precision, double precision) from public, anon, authenticated;

-- offres pour l'expéditeur : la plus proche en premier (position connue), sinon la moins chère
create or replace function public.net_request_offers2(_pickup bigint, _dropoff bigint, _size text default 'petit', _lat double precision default null, _lng double precision default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not exists (select 1 from cm_districts where id = _pickup and is_active) or not exists (select 1 from cm_districts where id = _dropoff and is_active) then
    raise exception 'Choisissez les quartiers dans la liste.';
  end if;
  return jsonb_build_object(
    'offers', coalesce((select jsonb_agg(jsonb_build_object('id', o.tariff_id, 'price', o.price, 'name', o.name, 'kind', o.kind, 'transport', o.transport,
        'logo', o.logo, 'done', o.done, 'covers_pickup', o.covers_pickup, 'distance_km', o.distance_km, 'eta_min', o.eta_min)
        order by o.distance_km nulls last, o.price, o.done desc)
      from public.net_request_offers_raw(_pickup, _dropoff, coalesce(_size, 'petit'), '{}', _lat, _lng) o), '[]'::jsonb),
    'amachia_price', public.net_default_fee(_dropoff));
end $$;
grant execute on function public.net_request_offers2(bigint, bigint, text, double precision, double precision) to anon, authenticated;

-- compatibilité (admin) : ancienne fonction, sans position
create or replace function public.net_request_offers(_pickup bigint, _dropoff bigint, _size text default 'petit')
returns jsonb language sql stable security definer set search_path = public as $$
  select public.net_request_offers2(_pickup, _dropoff, _size, null, null)
$$;
grant execute on function public.net_request_offers(bigint, bigint, text) to anon, authenticated;

-- ---------------------------------------------------------------------
-- Livreurs dans une ville : inscrits (validés) et actifs maintenant
-- ---------------------------------------------------------------------
create or replace function public.net_city_couriers(_city text)
returns jsonb language sql stable security definer set search_path = public as $$
  with cc as (
    select c.* from couriers c
    left join carriers k on k.id = c.carrier_id
    where c.status = 'active' and not c.company_disabled
      and ((c.network_kind = 'independant' and c.network_status = 'actif') or (c.network_kind = 'entreprise' and k.network_status = 'actif'))
      and (lower(c.city) = lower(btrim(_city)) or exists (
        select 1 from delivery_tariffs t join cm_districts d on d.id = t.district_id
        where lower(d.city) = lower(btrim(_city)) and ((t.courier_id = c.id) or (t.carrier_id is not null and t.carrier_id = c.carrier_id))))
  )
  select jsonb_build_object(
    'total', (select count(*) from cc),
    'active', (select count(*) from cc where availability <> 'offline' and coalesce(last_seen_at, last_loc_at, '-infinity') > now() - interval '2 hours'),
    'available', (select count(*) from cc where availability = 'available' and coalesce(last_seen_at, last_loc_at, '-infinity') > now() - interval '2 hours'),
    'companies', (select count(distinct carrier_id) from cc where carrier_id is not null),
    'districts_covered', (select count(distinct t.district_id) from delivery_tariffs t join cm_districts d on d.id = t.district_id where lower(d.city) = lower(btrim(_city)) and public.net_tariff_live(t)))
$$;
grant execute on function public.net_city_couriers(text) to anon, authenticated;

-- ---------------------------------------------------------------------
-- Attribution : au plus proche (position de l'enlèvement connue), sinon au moins cher
-- ---------------------------------------------------------------------
create or replace function public.net_request_assign(_req uuid, _tariff uuid default null)
returns void language plpgsql security definer set search_path = public as $$
declare r delivery_requests; o record;
begin
  select * into r from delivery_requests where id = _req for update;
  if r.id is null or r.status <> 'en_attente' then return; end if;
  select * into o from public.net_request_offers_raw(r.pickup_district_id, r.dropoff_district_id, r.parcel_size, r.tried, r.pickup_lat, r.pickup_lng) x
    where _tariff is null or x.tariff_id = _tariff
    order by x.distance_km nulls last, x.price, x.covers_pickup desc, x.done desc limit 1;
  if o.tariff_id is null then
    update delivery_requests set tariff_id = null, courier_id = null, carrier_id = null, respond_before = null, updated_at = now() where id = r.id;
    perform public.net_req_event(r.id, 'en_attente', 'Recherche d''un livreur par l''équipe Amachia');
    return;
  end if;
  update delivery_requests set tariff_id = o.tariff_id, courier_id = o.courier_id, carrier_id = o.carrier_id,
    respond_before = now() + interval '10 minutes', tried = tried || coalesce(o.courier_id, o.carrier_id), updated_at = now()
  where id = r.id;
  perform public.net_req_event(r.id, 'en_attente', 'Demande envoyée à ' || o.name || coalesce(' (à ' || o.distance_km::text || ' km)', ''));
end $$;
revoke execute on function public.net_request_assign(uuid, uuid) from public, anon, authenticated;

-- l'expéditeur met à jour sa position (partage en direct) tant que le colis n'est pas récupéré
create or replace function public.net_request_update_pickup(_code text, _lat double precision, _lng double precision, _accuracy int default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if _lat not between 1.5 and 13.5 or _lng not between 8 and 16.5 then return; end if;
  update delivery_requests set pickup_lat = _lat, pickup_lng = _lng, pickup_loc_at = now(), pickup_accuracy = _accuracy, updated_at = now()
  where tracking_code = upper(btrim(_code)) and sender_user_id = auth.uid() and status in ('en_attente', 'accepte');
end $$;
revoke execute on function public.net_request_update_pickup(text, double precision, double precision, int) from public, anon;
grant execute on function public.net_request_update_pickup(text, double precision, double precision, int) to authenticated;

-- création d'un envoi : position de l'enlèvement, nature du colis obligatoire, livreur le plus proche
create or replace function public.net_request_create(_p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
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
  if length(btrim(coalesce(_p->>'pickup_address', ''))) < 3 or length(btrim(coalesce(_p->>'dropoff_address', ''))) < 3 then raise exception 'Précisez les adresses (repère, rue, immeuble…).'; end if;
  if sz not in ('petit', 'moyen', 'volumineux') then raise exception 'Type de colis invalide.'; end if;
  if length(btrim(coalesce(_p->>'parcel_description', ''))) < 2 then raise exception 'Précisez de quel genre de colis il s''agit (chaussures, téléphone, cosmétiques…).'; end if;
  if nullif(_p->>'pickup_lat', '') is not null and (((_p->>'pickup_lat')::float8) not between 1.5 and 13.5 or ((_p->>'pickup_lng')::float8) not between 8 and 16.5) then
    raise exception 'Position hors du Cameroun : réessayez le partage de position.';
  end if;
  if coalesce(_p->>'payment_method', '') not in ('especes_expediteur', 'especes_destinataire', 'momo_livreur') then raise exception 'Choisissez le mode de paiement.'; end if;
  if nullif(_p->>'scheduled_at', '') is not null then
    sched := (_p->>'scheduled_at')::timestamptz;
    if sched < now() + interval '30 minutes' then raise exception 'Une livraison programmée doit être prévue au moins 30 minutes à l''avance.'; end if;
    if sched > now() + interval '14 days' then raise exception 'Une livraison peut être programmée jusqu''à 14 jours à l''avance.'; end if;
  end if;
  -- prix calculé ici : offre choisie (si elle est toujours valable) ou la moins chère, sinon prix Amachia du quartier
  select * into o from public.net_request_offers_raw(pk.id, dp.id, sz, '{}', nullif(_p->>'pickup_lat', '')::float8, nullif(_p->>'pickup_lng', '')::float8) x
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
  perform public.net_req_event(rid, 'en_attente', 'Demande créée');
  perform public.net_request_assign(rid, o.tariff_id);
  return jsonb_build_object('tracking_code', code, 'price', coalesce(o.price, public.net_default_fee(dp.id)), 'distance_km', o.distance_km, 'eta_min', o.eta_min);
end $$;

-- fiche d'un envoi : distance / délai du livreur, position de l'enlèvement pour le livreur
create or replace function public.net_request_json(r public.delivery_requests, _full boolean)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('tracking_code', r.tracking_code, 'status', r.status, 'price', r.price, 'parcel_size', r.parcel_size,
    'pickup_district', pk.name, 'dropoff_district', dp.name, 'city', dp.city, 'scheduled_at', r.scheduled_at, 'created_at', r.created_at,
    'accepted_at', r.accepted_at, 'picked_at', r.picked_at, 'delivered_at', r.delivered_at, 'cancelled_at', r.cancelled_at, 'cancel_reason', r.cancel_reason,
    'payment_method', r.payment_method, 'waiting_amachia', r.status = 'en_attente' and r.courier_id is null and r.carrier_id is null,
    'provider', case when r.status in ('accepte', 'en_route', 'livre') then jsonb_build_object(
        'name', coalesce(k.name, split_part(c.full_name, ' ', 1)), 'courier', case when r.carrier_id is not null then split_part(c.full_name, ' ', 1) end,
        'transport', c.vehicle_type, 'photo', coalesce(c.photo_url, k.logo_url),
        'phone', case when _full and r.status in ('accepte', 'en_route') then c.phone end,
        'distance_km', case when r.status = 'accepte' then round(public.net_km(r.pickup_lat, r.pickup_lng, cp.lat, cp.lng)::numeric, 1) end,
        'eta_min', case when r.status = 'accepte' then public.net_eta_min(public.net_km(r.pickup_lat, r.pickup_lng, cp.lat, cp.lng), c.vehicle_type) end) end,
    'location_shared', r.pickup_lat is not null,
    'events', (select jsonb_agg(jsonb_build_object('status', e.status, 'label', e.label, 'at', e.at) order by e.at) from delivery_request_events e where e.request_id = r.id))
    || case when _full then jsonb_build_object('sender_name', r.sender_name, 'recipient_name', r.recipient_name, 'recipient_phone', r.recipient_phone,
         'pickup_address', r.pickup_address, 'pickup_lat', r.pickup_lat, 'pickup_lng', r.pickup_lng, 'pickup_loc_at', r.pickup_loc_at, 'dropoff_address', r.dropoff_address, 'parcel_description', r.parcel_description, 'note', r.note) else '{}'::jsonb end
  from cm_districts pk
  join cm_districts dp on dp.id = r.dropoff_district_id
  left join couriers c on c.id = r.courier_id
  left join carriers k on k.id = r.carrier_id
  left join lateral (select * from public.net_courier_pos(c)) cp on true
  where pk.id = r.pickup_district_id
$$;
