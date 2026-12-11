-- Amachia Prime : nom et prénom séparés, date de naissance (18 ans minimum, contrôlé ici), nom du titulaire du compte de paiement
alter table public.couriers add column if not exists first_name text, add column if not exists last_name text,
  add column if not exists birth_date date, add column if not exists momo_name text;
alter table public.carriers add column if not exists manager_first_name text, add column if not exists manager_last_name text,
  add column if not exists manager_birth_date date, add column if not exists momo_name text;

create or replace function public.net_check_adult(_d text, _who text)
returns void language plpgsql stable as $$
declare d date;
begin
  begin d := _d::date; exception when others then d := null; end;
  if d is null then raise exception 'Indiquez la date de naissance complète (jour, mois et année).'; end if;
  if d > current_date - interval '18 years' then
    if _who = 'Vous' then raise exception 'Vous devez avoir au moins 18 ans pour vous inscrire sur Amachia Prime.';
    else raise exception '% doit avoir au moins 18 ans.', _who; end if;
  end if;
  if d < date '1920-01-01' then raise exception 'Date de naissance invalide.'; end if;
end $$;

CREATE OR REPLACE FUNCTION public.admin_network_accounts(_status text DEFAULT NULL::text, _kind text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare since timestamptz := now() - interval '30 days';
begin
  perform public.admin_guard('admin_network_accounts');
  return coalesce((select jsonb_agg(x order by x->>'status' = 'en_attente' desc, x->>'created_at' desc) from (
    select jsonb_build_object('kind', 'independant', 'id', c.id, 'name', c.full_name, 'phone', c.phone, 'email', c.email, 'city', c.city,
      'status', c.network_status, 'transport', c.vehicle_type, 'vehicle_plate', c.vehicle_plate, 'momo', c.momo_number, 'momo_network', c.momo_network, 'momo_name', c.momo_name, 'birth_date', c.birth_date,
      'photo_url', c.photo_url, 'has_id', c.id_front_path is not null, 'has_id_back', c.id_back_path is not null, 'docs', coalesce((select jsonb_agg(x) from jsonb_object_keys(c.network_docs) x), '[]'::jsonb), 'created_at', c.created_at,
      'review_note', c.review_note, 'available', c.availability <> 'offline', 'courier_code', c.courier_code,
      'tariffs', (select count(*) from delivery_tariffs t where t.courier_id = c.id and t.price is not null),
      'stats', public.net_stats(c.id, null, since)) x
    from couriers c where c.network_kind = 'independant'
      and (_status is null or c.network_status = _status) and (_kind is null or _kind = 'independant')
    union all
    select jsonb_build_object('kind', 'entreprise', 'id', k.id, 'name', k.name, 'phone', k.phone, 'email', k.email, 'city', k.city,
      'status', k.network_status, 'rccm_niu', k.rccm_niu, 'manager_name', k.manager_name, 'momo', k.momo_number, 'momo_network', k.momo_network, 'momo_name', k.momo_name, 'birth_date', k.manager_birth_date,
      'logo_url', k.logo_url, 'has_rccm', k.rccm_path is not null, 'docs', coalesce((select jsonb_agg(x) from jsonb_object_keys(k.network_docs) x), '[]'::jsonb), 'created_at', k.created_at, 'review_note', k.review_note,
      'couriers', (select count(*) from couriers where carrier_id = k.id),
      'tariffs', (select count(*) from delivery_tariffs t where t.carrier_id = k.id and t.price is not null),
      'stats', public.net_stats(null, k.id, since))
    from carriers k where k.network_status is not null
      and (_status is null or k.network_status = _status) and (_kind is null or _kind = 'entreprise')) s), '[]'::jsonb);
end $function$
;

CREATE OR REPLACE FUNCTION public.net_me()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare c couriers := public.net_my_courier(); k carriers := public.net_my_carrier(); since timestamptz := date_trunc('month', now());
begin
  if auth.uid() is null then return null; end if;
  if c.id is not null then
    return jsonb_build_object('kind', 'independant', 'status', c.network_status, 'review_note', c.review_note,
      'profile', jsonb_build_object('id', c.id, 'full_name', c.full_name, 'phone', c.phone, 'email', c.email, 'photo_url', c.photo_url, 'city', c.city,
        'transport', c.vehicle_type, 'vehicle_plate', c.vehicle_plate, 'momo_number', c.momo_number, 'momo_network', c.momo_network, 'momo_name', c.momo_name, 'birth_date', c.birth_date, 'first_name', c.first_name, 'last_name', c.last_name,
        'available', c.availability <> 'offline', 'courier_code', c.courier_code, 'has_id', c.id_front_path is not null, 'created_at', c.created_at),
      'stats', public.net_stats(c.id, null, since));
  elsif k.id is not null then
    return jsonb_build_object('kind', 'entreprise', 'status', k.network_status, 'review_note', k.review_note,
      'profile', jsonb_build_object('id', k.id, 'company_name', k.name, 'rccm_niu', k.rccm_niu, 'manager_name', k.manager_name, 'phone', k.phone,
        'email', k.email, 'city', k.city, 'logo_url', k.logo_url, 'momo_number', k.momo_number, 'momo_network', k.momo_network, 'momo_name', k.momo_name, 'created_at', k.created_at,
        'couriers', (select count(*) from couriers where carrier_id = k.id), 'couriers_active', (select count(*) from couriers where carrier_id = k.id and status = 'active' and not company_disabled)),
      'stats', public.net_stats(null, k.id, since));
  end if;
  return jsonb_build_object('kind', null);
end $function$
;

CREATE OR REPLACE FUNCTION public.net_register_company(_p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare uid uuid := auth.uid(); ph text := public.net_phone9(_p->>'phone'); mo text := public.net_phone9(_p->>'momo_number');
  ids bigint[]; kid uuid; d bigint; docs jsonb; em text := lower(btrim(coalesce(_p->>'email', '')));
begin
  if uid is null then raise exception 'Connectez-vous d''abord (vérification de votre e-mail).'; end if;
  perform public.net_throttle('register', 5, interval '1 hour');
  if exists (select 1 from couriers where user_id = uid) or exists (select 1 from carriers where owner_user_id = uid) then
    raise exception 'Un compte Amachia Prime existe déjà pour cet e-mail.';
  end if;
  if coalesce((_p->>'consent')::boolean, false) is not true then raise exception 'Vous devez accepter le traitement des données personnelles.'; end if;
  if length(btrim(coalesce(_p->>'company_name', ''))) < 2 then raise exception 'Indiquez le nom de l''entreprise.'; end if;
  if length(btrim(coalesce(_p->>'rccm_niu', ''))) < 5 then raise exception 'Indiquez le RCCM ou le NIU de l''entreprise.'; end if;
  if length(btrim(coalesce(_p->>'manager_last_name', ''))) < 2 then raise exception 'Indiquez le nom du responsable.'; end if;
  if length(btrim(coalesce(_p->>'manager_first_name', ''))) < 2 then raise exception 'Indiquez le prénom du responsable.'; end if;
  perform public.net_check_adult(_p->>'manager_birth_date', 'Le responsable');
  if length(btrim(coalesce(_p->>'momo_name', ''))) < 3 then raise exception 'Indiquez le nom du titulaire du compte de paiement.'; end if;
  if ph !~ '^6\d{8}$' then raise exception 'Numéro de téléphone invalide (9 chiffres, commence par 6).'; end if;
  if em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Adresse e-mail invalide.'; end if;
  if mo !~ '^6\d{8}$' then raise exception 'Numéro Mobile Money / Orange Money invalide.'; end if;
  if coalesce(_p->>'momo_network', '') not in ('mtn', 'orange') then raise exception 'Choisissez MTN Mobile Money ou Orange Money.'; end if;
  docs := public.net_check_docs(coalesce(_p->'docs', '{}'::jsonb),
    array['rccm', 'niu', 'manager_id_front', 'manager_id_back'],
    array['rccm', 'niu', 'manager_id_front', 'manager_id_back', 'patente', 'statuts', 'localisation']);
  if exists (select 1 from carriers where lower(btrim(name)) = lower(btrim(_p->>'company_name'))) then raise exception 'Une entreprise porte déjà ce nom sur Amachia Prime.'; end if;
  ids := public.net_check_districts(_p->>'city', array(select jsonb_array_elements_text(coalesce(_p->'districts', '[]'))::bigint));
  insert into carriers (manager_first_name, manager_last_name, manager_birth_date, momo_name, name, logo_url, contact_name, phone, email, city, cities, is_active, owner_user_id, rccm_niu, manager_name,
    momo_number, momo_network, network_status, consent_at, rccm_path, network_docs)
  values (left(btrim(_p->>'manager_first_name'), 60), upper(left(btrim(_p->>'manager_last_name'), 60)), (_p->>'manager_birth_date')::date, left(btrim(_p->>'momo_name'), 80),
    left(btrim(_p->>'company_name'), 80), nullif(_p->>'logo_url', ''), left(btrim(_p->>'manager_first_name') || ' ' || upper(btrim(_p->>'manager_last_name')), 80), ph, em, btrim(_p->>'city'),
    array[btrim(_p->>'city')], false, uid, upper(btrim(_p->>'rccm_niu')), left(btrim(_p->>'manager_first_name') || ' ' || upper(btrim(_p->>'manager_last_name')), 80), mo, _p->>'momo_network', 'en_attente', now(),
    docs->>'rccm', docs)
  returning id into kid;
  foreach d in array ids loop
    insert into delivery_tariffs (carrier_id, district_id, price) values (kid, d, null) on conflict do nothing;
  end loop;
  perform public.net_log('register_company', 'carrier', kid);
  return jsonb_build_object('ok', true, 'kind', 'entreprise');
end $function$
;

CREATE OR REPLACE FUNCTION public.net_register_independent(_p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare uid uuid := auth.uid(); ph text := public.net_phone9(_p->>'phone'); mo text := public.net_phone9(_p->>'momo_number');
  veh text := _p->>'transport'; ids bigint[]; cid uuid; d bigint; docs jsonb;
begin
  if uid is null then raise exception 'Connectez-vous d''abord (vérification de votre e-mail).'; end if;
  perform public.net_throttle('register', 5, interval '1 hour');
  if exists (select 1 from couriers where user_id = uid) or exists (select 1 from carriers where owner_user_id = uid) then
    raise exception 'Un compte Amachia Prime existe déjà pour cet e-mail.';
  end if;
  if coalesce((_p->>'consent')::boolean, false) is not true then raise exception 'Vous devez accepter le traitement de vos données personnelles.'; end if;
  if length(btrim(coalesce(_p->>'last_name', ''))) < 2 then raise exception 'Indiquez votre nom.'; end if;
  if length(btrim(coalesce(_p->>'first_name', ''))) < 2 then raise exception 'Indiquez votre prénom.'; end if;
  perform public.net_check_adult(_p->>'birth_date', 'Vous');
  if length(btrim(coalesce(_p->>'momo_name', ''))) < 3 then raise exception 'Indiquez le nom du titulaire du compte de paiement.'; end if;
  if ph !~ '^6\d{8}$' then raise exception 'Numéro de téléphone invalide (9 chiffres, commence par 6).'; end if;
  if mo !~ '^6\d{8}$' then raise exception 'Numéro Mobile Money / Orange Money invalide.'; end if;
  if coalesce(_p->>'momo_network', '') not in ('mtn', 'orange') then raise exception 'Choisissez MTN Mobile Money ou Orange Money.'; end if;
  if veh not in ('moto', 'voiture', 'velo', 'pied') then raise exception 'Choisissez votre moyen de transport.'; end if;
  if veh in ('moto', 'voiture') and length(btrim(coalesce(_p->>'vehicle_plate', ''))) < 4 then raise exception 'Indiquez l''immatriculation du véhicule.'; end if;
  docs := public.net_check_docs(coalesce(_p->'docs', '{}'::jsonb),
    array['id_front', 'id_back', 'selfie'] || case when veh in ('moto', 'voiture') then array['license_front', 'license_back'] else '{}'::text[] end,
    array['id_front', 'id_back', 'license_front', 'license_back', 'selfie']);
  if exists (select 1 from couriers where public.net_phone9(phone) = ph) then raise exception 'Ce numéro de téléphone est déjà utilisé par un livreur.'; end if;
  ids := public.net_check_districts(_p->>'city', array(select jsonb_array_elements_text(coalesce(_p->'districts', '[]'))::bigint));
  insert into couriers (first_name, last_name, birth_date, momo_name, full_name, phone, email, photo_url, city, districts, vehicle_type, vehicle_plate, status, availability, user_id,
    id_front_path, id_back_path, network_kind, network_status, momo_number, momo_network, consent_at, pay_per_delivery, network_docs)
  values (left(btrim(_p->>'first_name'), 60), upper(left(btrim(_p->>'last_name'), 60)), (_p->>'birth_date')::date, left(btrim(_p->>'momo_name'), 80),
    left(btrim(_p->>'first_name') || ' ' || upper(btrim(_p->>'last_name')), 80), ph, nullif(lower(btrim(coalesce(_p->>'email', ''))), ''), nullif(_p->>'photo_url', ''),
    btrim(_p->>'city'), array(select name from cm_districts where id = any(ids)), veh, nullif(upper(btrim(coalesce(_p->>'vehicle_plate', ''))), ''),
    'suspended', 'offline', uid, docs->>'id_front', docs->>'id_back', 'independant', 'en_attente', mo, _p->>'momo_network', now(), 0, docs)
  returning id into cid;
  foreach d in array ids loop
    insert into delivery_tariffs (courier_id, district_id, price) values (cid, d, null) on conflict do nothing;
  end loop;
  perform public.net_log('register_independent', 'courier', cid);
  return jsonb_build_object('ok', true, 'kind', 'independant');
end $function$
;

CREATE OR REPLACE FUNCTION public.net_update_profile(_p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare c couriers := public.net_my_courier(); k carriers := public.net_my_carrier(); mo text := public.net_phone9(_p->>'momo_number');
begin
  if mo <> '' and mo !~ '^6\d{8}$' then raise exception 'Numéro Mobile Money / Orange Money invalide.'; end if;
  if coalesce(_p->>'momo_network', 'mtn') not in ('mtn', 'orange') then raise exception 'Réseau Mobile Money invalide.'; end if;
  if c.id is not null then
    if coalesce(_p->>'transport', c.vehicle_type) not in ('moto', 'voiture', 'velo', 'pied') then raise exception 'Moyen de transport invalide.'; end if;
    update couriers set photo_url = coalesce(nullif(_p->>'photo_url', ''), photo_url),
      vehicle_type = coalesce(_p->>'transport', vehicle_type), vehicle_plate = coalesce(nullif(upper(btrim(coalesce(_p->>'vehicle_plate', ''))), ''), vehicle_plate),
      momo_number = coalesce(nullif(mo, ''), momo_number), momo_network = coalesce(_p->>'momo_network', momo_network),
      momo_name = coalesce(nullif(btrim(coalesce(_p->>'momo_name', '')), ''), momo_name),
      email = coalesce(nullif(lower(btrim(coalesce(_p->>'email', ''))), ''), email)
    where id = c.id;
  elsif k.id is not null then
    update carriers set logo_url = coalesce(nullif(_p->>'logo_url', ''), logo_url),
      manager_name = coalesce(nullif(btrim(coalesce(_p->>'manager_name', '')), ''), manager_name),
      momo_number = coalesce(nullif(mo, ''), momo_number), momo_network = coalesce(_p->>'momo_network', momo_network),
      momo_name = coalesce(nullif(btrim(coalesce(_p->>'momo_name', '')), ''), momo_name), updated_at = now()
    where id = k.id;
  else raise exception 'Compte introuvable.'; end if;
  return public.net_me();
end $function$
;
