-- Amachia Prime : photo du colis (facultative), repère facultatif si position GPS partagée,
-- commande sans compte (session invitée anonyme). Migration additive.

alter table public.delivery_requests add column if not exists parcel_photo text;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('parcel-photos', 'parcel-photos', false, 8388608, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do nothing;

-- qui peut voir la photo : l'expéditeur, le livreur / l'entreprise de la course, l'équipe Amachia
create or replace function public.net_can_see_parcel_photo(_name text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from delivery_requests r
    where r.parcel_photo = _name and (
      r.sender_user_id = auth.uid()
      or exists (select 1 from couriers c where c.user_id = auth.uid() and (c.id = r.courier_id or (r.carrier_id is not null and c.carrier_id = r.carrier_id)))
      or exists (select 1 from carriers k where k.owner_user_id = auth.uid() and k.id = r.carrier_id)
      or public.staff_can('livreurs')))
$$;
grant execute on function public.net_can_see_parcel_photo(text) to authenticated;

drop policy if exists "parcel-photos: expediteur envoie" on storage.objects;
create policy "parcel-photos: expediteur envoie" on storage.objects for insert to authenticated
  with check (bucket_id = 'parcel-photos' and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists "parcel-photos: lecture" on storage.objects;
create policy "parcel-photos: lecture" on storage.objects for select to authenticated
  using (bucket_id = 'parcel-photos' and ((storage.foldername(name))[1] = auth.uid()::text or public.net_can_see_parcel_photo(name)));

-- ajouter / changer la photo après la commande (tant que le colis n'est pas livré)
create or replace function public.net_request_set_photo(_code text, _path text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r delivery_requests;
begin
  select * into r from delivery_requests where tracking_code = upper(btrim(_code)) and sender_user_id = auth.uid();
  if r.id is null then raise exception 'Envoi introuvable.'; end if;
  if r.status not in ('en_attente', 'accepte', 'en_route') then raise exception 'Cet envoi est terminé.'; end if;
  if coalesce(_path, '') not like auth.uid()::text || '/%' then raise exception 'Photo invalide.'; end if;
  update delivery_requests set parcel_photo = left(_path, 300), updated_at = now() where id = r.id returning * into r;
  perform public.net_req_event(r.id, r.status, 'Photo du colis ajoutée');
  return public.net_request_json(r, true);
end $$;
revoke execute on function public.net_request_set_photo(text, text) from public, anon;
grant execute on function public.net_request_set_photo(text, text) to authenticated;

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
  if nullif(_p->>'parcel_photo', '') is not null then update delivery_requests set parcel_photo = left(_p->>'parcel_photo', 300) where id = rid; end if;
  perform public.net_req_event(rid, 'en_attente', 'Demande créée');
  perform public.net_request_assign(rid, o.tariff_id);
  return jsonb_build_object('tracking_code', code, 'price', coalesce(o.price, public.net_default_fee(dp.id)), 'distance_km', o.distance_km, 'eta_min', o.eta_min);
end $function$;

CREATE OR REPLACE FUNCTION public.net_request_json(r delivery_requests, _full boolean)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
         'pickup_address', r.pickup_address, 'pickup_lat', r.pickup_lat, 'pickup_lng', r.pickup_lng, 'pickup_loc_at', r.pickup_loc_at, 'dropoff_address', r.dropoff_address, 'parcel_description', r.parcel_description, 'parcel_photo', r.parcel_photo, 'note', r.note) else '{}'::jsonb end
  from cm_districts pk
  join cm_districts dp on dp.id = r.dropoff_district_id
  left join couriers c on c.id = r.courier_id
  left join carriers k on k.id = r.carrier_id
  left join lateral (select * from public.net_courier_pos(c)) cp on true
  where pk.id = r.pickup_district_id
$function$;

-- les sessions invitées (commande sans compte) ne créent pas de fiche client
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path to 'public' as $$
begin
  if coalesce(new.is_anonymous, false) then return new; end if;
  insert into public.profiles (id, full_name, email, phone)
  values (new.id, coalesce(new.raw_user_meta_data->>'full_name', ''), new.email, coalesce(new.raw_user_meta_data->>'phone', ''))
  on conflict (id) do nothing;
  insert into public.user_roles (user_id, role) values (new.id, 'user') on conflict do nothing;
  return new;
end $$;
