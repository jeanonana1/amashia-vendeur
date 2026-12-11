-- Amachia Prime : livreur le plus proche même sans partage de position
-- (position approximative du quartier d'enlèvement, calculée par le site ; utilisée seulement pour choisir le livreur,
--  jamais enregistrée comme position de l'expéditeur). Migration additive : remplace seulement la fonction.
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
  perform public.net_req_event(rid, 'en_attente', 'Demande créée');
  perform public.net_request_assign(rid, o.tariff_id);
  return jsonb_build_object('tracking_code', code, 'price', coalesce(o.price, public.net_default_fee(dp.id)), 'distance_km', o.distance_km, 'eta_min', o.eta_min);
end $$;
