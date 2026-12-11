-- =====================================================================================
-- Amachia Prime v4 (ajouts uniquement, aucune donnée supprimée)
--  * véhicules : moto, voiture, camionnette, fourgon (plus de vélo / à pied pour les nouveaux comptes) ; plaque facultative
--  * livreurs d'entreprise : plus de quartiers propres (ils livrent dans toute la zone de l'entreprise)
--  * siège de l'entreprise : position GPS (par défaut) ou plan de localisation
--  * un seul téléphone par livreur : IMEI + identifiant de l'appareil ; autre téléphone refusé ;
--    entreprise seule à modifier l'IMEI de ses livreurs, l'indépendant gère le sien
--  * activation dans l'application : le code reçu suffit (identifiant LIV plus redemandé)
--  * numéro WhatsApp d'Amachia Prime réglable par l'admin
-- =====================================================================================
alter table public.couriers drop constraint if exists couriers_vehicle_type_check;
alter table public.couriers add constraint couriers_vehicle_type_check
  check (vehicle_type = any (array['moto', 'voiture', 'tricycle', 'velo', 'camionnette', 'pied', 'fourgon']));
alter table public.couriers add column if not exists imei text;
alter table public.couriers add column if not exists bound_device_id text;
alter table public.couriers add column if not exists bound_device_label text;
alter table public.couriers add column if not exists bound_at timestamptz;
alter table public.carriers add column if not exists hq_lat double precision;
alter table public.carriers add column if not exists hq_lng double precision;
alter table public.carriers add column if not exists hq_accuracy int;
alter table public.carriers add column if not exists hq_address text;
alter table public.platform_settings add column if not exists prime_whatsapp text;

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
  if veh not in ('moto', 'voiture', 'camionnette', 'fourgon') then raise exception 'Choisissez votre moyen de transport.'; end if;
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
    insert into delivery_tariffs (courier_id, district_id, price) values (cid, d, public.net_default_fee(d)) on conflict do nothing;
  end loop;
  perform public.net_log('register_independent', 'courier', cid);
  return jsonb_build_object('ok', true, 'kind', 'independant');
end $function$;

CREATE OR REPLACE FUNCTION public.net_company_save_courier(_p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare k carriers := public.net_my_carrier(); ph text := public.net_phone9(_p->>'phone'); veh text := coalesce(_p->>'transport', 'moto');
  cid uuid := nullif(_p->>'id', '')::uuid; ex couriers;
begin
  if k.id is null then raise exception 'Réservé aux entreprises.'; end if;
  if k.network_status <> 'actif' then raise exception 'Votre entreprise doit d''abord être validée par Amachia pour ajouter des livreurs.'; end if;
  perform public.net_throttle('company_courier', 60, interval '1 hour');
  if length(btrim(coalesce(_p->>'full_name', ''))) < 3 then raise exception 'Indiquez le nom complet du livreur.'; end if;
  if ph !~ '^6\d{8}$' then raise exception 'Numéro de téléphone invalide (9 chiffres, commence par 6).'; end if;
  if veh not in ('moto', 'voiture', 'camionnette', 'fourgon') then raise exception 'Moyen de transport invalide.'; end if;
  -- IMEI du téléphone du livreur : saisi par l'entreprise (obligatoire à la création), modifiable uniquement par elle
  if nullif(regexp_replace(coalesce(_p->>'imei', ''), '\D', '', 'g'), '') is not null and not public.imei_valid(_p->>'imei') then
    raise exception 'IMEI invalide : 15 chiffres (composez *#06# sur le téléphone du livreur pour l''afficher).';
  end if;
  if cid is null and nullif(regexp_replace(coalesce(_p->>'imei', ''), '\D', '', 'g'), '') is null then raise exception 'Indiquez l''IMEI du téléphone du livreur (composez *#06# sur son téléphone).'; end if;
  if nullif(regexp_replace(coalesce(_p->>'imei', ''), '\D', '', 'g'), '') is not null and exists (select 1 from couriers where imei = regexp_replace(_p->>'imei', '\D', '', 'g') and id is distinct from cid) then
    raise exception 'Cet IMEI est déjà relié à un autre livreur.';
  end if;
  if nullif(_p->>'id_front_path', '') is not null and (_p->>'id_front_path') !~ ('^net/' || auth.uid()::text || '/') then raise exception 'Pièce d''identité invalide.'; end if;
  if exists (select 1 from couriers where public.net_phone9(phone) = ph and id is distinct from cid) then raise exception 'Ce numéro est déjà utilisé par un autre livreur.'; end if;
  if cid is null then
    if nullif(_p->>'id_front_path', '') is null then raise exception 'Ajoutez la pièce d''identité du livreur.'; end if;
    insert into couriers (full_name, phone, city, districts, vehicle_type, vehicle_plate, status, availability, carrier_id, id_front_path, id_back_path,
      network_kind, network_status, pay_per_delivery, photo_url)
    values (left(btrim(_p->>'full_name'), 80), ph, k.city, '{}'::text[], veh,
      nullif(upper(btrim(coalesce(_p->>'vehicle_plate', ''))), ''), 'active', 'offline', k.id, _p->>'id_front_path', nullif(_p->>'id_back_path', ''),
      'entreprise', 'actif', 0, nullif(_p->>'photo_url', ''))
    returning id into cid;
    update couriers set imei = regexp_replace(_p->>'imei', '\D', '', 'g') where id = cid;
    perform public.net_log('company_add_courier', 'courier', cid);
  else
    select * into ex from couriers where id = cid and carrier_id = k.id;
    if ex.id is null then raise exception 'Livreur introuvable dans votre équipe.'; end if;
    update couriers set full_name = left(btrim(_p->>'full_name'), 80), phone = ph, vehicle_type = veh,
      vehicle_plate = nullif(upper(btrim(coalesce(_p->>'vehicle_plate', ''))), ''),
      id_front_path = coalesce(nullif(_p->>'id_front_path', ''), id_front_path), id_back_path = coalesce(nullif(_p->>'id_back_path', ''), id_back_path),
      photo_url = coalesce(nullif(_p->>'photo_url', ''), photo_url)
    where id = cid;
    if nullif(regexp_replace(coalesce(_p->>'imei', ''), '\D', '', 'g'), '') is not null and regexp_replace(_p->>'imei', '\D', '', 'g') is distinct from ex.imei then
      -- nouveau téléphone : l'ancien est détaché, le prochain appareil connecté sera relié
      update couriers set imei = regexp_replace(_p->>'imei', '\D', '', 'g'), bound_device_id = null, bound_device_label = null, bound_at = null where id = cid;
    end if;
    perform public.net_log('company_edit_courier', 'courier', cid);
  end if;
  return jsonb_build_object('id', cid);
end $function$;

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
    if coalesce(_p->>'transport', c.vehicle_type) not in ('moto', 'voiture', 'camionnette', 'fourgon') then raise exception 'Moyen de transport invalide.'; end if;
    update couriers set photo_url = coalesce(nullif(_p->>'photo_url', ''), photo_url),
      vehicle_type = coalesce(_p->>'transport', vehicle_type), vehicle_plate = case when _p ? 'vehicle_plate' then nullif(upper(btrim(coalesce(_p->>'vehicle_plate', ''))), '') else vehicle_plate end,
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
end $function$;

CREATE OR REPLACE FUNCTION public.net_company_couriers(_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare k carriers := public.net_my_carrier(); since timestamptz := now() - make_interval(days => least(greatest(coalesce(_days, 30), 1), 366));
begin
  if k.id is null then raise exception 'Réservé aux entreprises.'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'full_name', c.full_name, 'phone', c.phone, 'transport', c.vehicle_type,
      'vehicle_plate', c.vehicle_plate, 'imei', c.imei, 'device', c.bound_device_label, 'device_bound_at', c.bound_at, 'districts', c.districts, 'status', c.status, 'disabled', c.company_disabled, 'availability', c.availability,
      'activated', c.user_id is not null, 'courier_code', c.courier_code, 'photo_url', c.photo_url, 'has_id', c.id_front_path is not null,
      'last_seen_at', c.last_seen_at,
      'stats', public.net_stats(c.id, null, since)) order by c.full_name)
    from couriers c where c.carrier_id = k.id), '[]'::jsonb);
end $function$;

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
  -- siège : position GPS partagée (par défaut) ou plan de localisation
  if nullif(_p->>'hq_lat', '') is not null and (((_p->>'hq_lat')::float8) not between 1.5 and 13.5 or ((_p->>'hq_lng')::float8) not between 8 and 16.5) then
    raise exception 'Position du siège hors du Cameroun : réessayez le partage de position.';
  end if;
  if nullif(_p->>'hq_lat', '') is null and docs->>'localisation' is null then raise exception 'Indiquez où se trouve votre siège : partagez sa position ou ajoutez un plan de localisation.'; end if;
  if exists (select 1 from carriers where lower(btrim(name)) = lower(btrim(_p->>'company_name'))) then raise exception 'Une entreprise porte déjà ce nom sur Amachia Prime.'; end if;
  ids := public.net_check_districts(_p->>'city', array(select jsonb_array_elements_text(coalesce(_p->'districts', '[]'))::bigint));
  insert into carriers (manager_first_name, manager_last_name, manager_birth_date, momo_name, name, logo_url, contact_name, phone, email, city, cities, is_active, owner_user_id, rccm_niu, manager_name,
    momo_number, momo_network, network_status, consent_at, rccm_path, network_docs)
  values (left(btrim(_p->>'manager_first_name'), 60), upper(left(btrim(_p->>'manager_last_name'), 60)), (_p->>'manager_birth_date')::date, left(btrim(_p->>'momo_name'), 80),
    left(btrim(_p->>'company_name'), 80), nullif(_p->>'logo_url', ''), left(btrim(_p->>'manager_first_name') || ' ' || upper(btrim(_p->>'manager_last_name')), 80), ph, em, btrim(_p->>'city'),
    array[btrim(_p->>'city')], false, uid, upper(btrim(_p->>'rccm_niu')), left(btrim(_p->>'manager_first_name') || ' ' || upper(btrim(_p->>'manager_last_name')), 80), mo, _p->>'momo_network', 'en_attente', now(),
    docs->>'rccm', docs)
  returning id into kid;
  update carriers set hq_lat = nullif(_p->>'hq_lat', '')::float8, hq_lng = nullif(_p->>'hq_lng', '')::float8, hq_accuracy = nullif(_p->>'hq_accuracy', '')::numeric::int, hq_address = nullif(left(btrim(coalesce(_p->>'hq_address', '')), 200), '') where id = kid;
  foreach d in array ids loop
    insert into delivery_tariffs (carrier_id, district_id, price) values (kid, d, public.net_default_fee(d)) on conflict do nothing;
  end loop;
  perform public.net_log('register_company', 'carrier', kid);
  return jsonb_build_object('ok', true, 'kind', 'entreprise');
end $function$;

-- activation dans l'application : le code (téléphone + 6 chiffres) prouve l'identité → identifiant validé d'office
create or replace function public.courier_link_account(_courier uuid, _user uuid)
returns void language sql security definer set search_path to 'public' as $$
  update couriers set user_id = _user, activation_hash = null, activation_expires = null, activation_attempts = 0,
    code_verified_at = coalesce(code_verified_at, now()) where id = _courier;
$$;

-- appelée par l'application à chaque ouverture : relie le compte au 1er téléphone, refuse tout autre téléphone
create or replace function public.courier_register_phone(_info jsonb) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare c couriers := current_courier(); dev text := left(btrim(coalesce(_info->>'device_id', '')), 64); ph courier_phones;
  lbl text := nullif(btrim(concat_ws(' ', nullif(_info->>'manufacturer', ''), nullif(_info->>'model', ''))), '');
begin
  if c.id is null then return jsonb_build_object('ok', false); end if;
  if dev = '' then return jsonb_build_object('ok', false); end if;
  if c.bound_device_id is not null and c.bound_device_id <> dev then
    return jsonb_build_object('ok', false, 'blocked', true, 'model', coalesce(c.bound_device_label, 'un autre téléphone'), 'company', c.carrier_id is not null);
  end if;
  if c.bound_device_id is null then
    update couriers set bound_device_id = dev, bound_device_label = left(lbl, 80), bound_at = now() where id = c.id;
  end if;
  insert into courier_phones (courier_id, device_id, manufacturer, model, android, app_build, is_first, imei)
  values (c.id, dev, left(_info->>'manufacturer', 60), left(_info->>'model', 80), left(_info->>'android', 40), nullif(_info->>'build', '')::int,
    not exists (select 1 from courier_phones p where p.courier_id = c.id), c.imei)
  on conflict (courier_id, device_id) do update set manufacturer = excluded.manufacturer, model = excluded.model, android = excluded.android,
    app_build = excluded.app_build, last_seen_at = now(), imei = coalesce(courier_phones.imei, excluded.imei)
  returning * into ph;
  return jsonb_build_object('ok', true, 'imei_required', coalesce(ph.imei, c.imei) is null);
end $$;

create or replace function public.courier_set_imei(_device_id text, _imei text) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare c couriers := current_courier(); d text := regexp_replace(coalesce(_imei, ''), '\D', '', 'g');
begin
  if c.id is null then raise exception 'Compte livreur non activé.'; end if;
  if c.carrier_id is not null and c.imei is not null then raise exception 'Seule votre entreprise peut modifier l''IMEI de votre téléphone.'; end if;
  if not imei_valid(d) then raise exception 'IMEI invalide : il doit comporter 15 chiffres (composez *#06# pour l''afficher).'; end if;
  if exists (select 1 from couriers where imei = d and id <> c.id) then raise exception 'Cet IMEI est déjà relié à un autre livreur.'; end if;
  update courier_phones set imei = d where courier_id = c.id and device_id = left(_device_id, 64);
  if not found then raise exception 'Téléphone non enregistré : relancez l''application.'; end if;
  update couriers set imei = d where id = c.id;
  return jsonb_build_object('ok', true);
end $$;

-- espace web : téléphone relié au compte (indépendant : modifiable par lui-même)
create or replace function public.net_my_device() returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare c couriers;
begin
  select * into c from couriers where user_id = auth.uid() and network_kind = 'independant' limit 1;
  if c.id is null then return null; end if;
  return jsonb_build_object('imei', c.imei, 'device', c.bound_device_label, 'bound_at', c.bound_at);
end $$;

create or replace function public.net_set_my_device(_imei text, _unbind boolean default false) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare c couriers; d text := regexp_replace(coalesce(_imei, ''), '\D', '', 'g');
begin
  select * into c from couriers where user_id = auth.uid() and network_kind = 'independant' limit 1;
  if c.id is null then raise exception 'Réservé aux livreurs indépendants : l''IMEI d''un livreur d''entreprise est géré par son entreprise.'; end if;
  perform public.net_throttle('device_change', 10, interval '1 day');
  if d <> '' and not public.imei_valid(d) then raise exception 'IMEI invalide : 15 chiffres (composez *#06# pour l''afficher).'; end if;
  if d <> '' and exists (select 1 from couriers where imei = d and id <> c.id) then raise exception 'Cet IMEI est déjà relié à un autre livreur.'; end if;
  update couriers set imei = coalesce(nullif(d, ''), imei),
    bound_device_id = case when _unbind or (d <> '' and d is distinct from c.imei) then null else bound_device_id end,
    bound_device_label = case when _unbind or (d <> '' and d is distinct from c.imei) then null else bound_device_label end,
    bound_at = case when _unbind or (d <> '' and d is distinct from c.imei) then null else bound_at end
  where id = c.id;
  perform public.net_log('device_change', 'courier', c.id);
  return public.net_my_device();
end $$;

-- entreprise : détacher le téléphone d'un de ses livreurs (il pourra se connecter sur un nouveau téléphone)
create or replace function public.net_company_reset_device(_id uuid) returns void
language plpgsql security definer set search_path to 'public' as $$
declare k carriers := public.net_my_carrier();
begin
  if k.id is null then raise exception 'Réservé aux entreprises.'; end if;
  update couriers set bound_device_id = null, bound_device_label = null, bound_at = null where id = _id and carrier_id = k.id;
  if not found then raise exception 'Livreur introuvable dans votre équipe.'; end if;
  perform public.net_log('company_reset_device', 'courier', _id);
end $$;

-- WhatsApp d'Amachia Prime (pied de page) : lecture publique, modification par l'admin
create or replace function public.prime_contact() returns jsonb
language sql stable security definer set search_path to 'public' as $$
  select jsonb_build_object('whatsapp', (select prime_whatsapp from platform_settings order by id limit 1));
$$;
create or replace function public.admin_set_prime_whatsapp(_phone text) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare d text := regexp_replace(coalesce(_phone, ''), '\D', '', 'g');
begin
  perform public.admin_guard('admin_set_prime_whatsapp');
  if d like '237%' and length(d) = 12 then d := substr(d, 4); end if;
  if d <> '' and d !~ '^6\d{8}$' then raise exception 'Numéro WhatsApp invalide (9 chiffres, commence par 6).'; end if;
  update platform_settings set prime_whatsapp = nullif(d, ''), updated_at = now() where id = (select id from platform_settings order by id limit 1);
  return public.prime_contact();
end $$;
insert into public.admin_fn_sections (fn, sections) values ('admin_set_prime_whatsapp', array['personnalisation'])
on conflict (fn) do update set sections = excluded.sections;

-- connexion par numéro de téléphone sur le site Prime : adresse du compte retrouvée côté serveur uniquement
create or replace function public.net_phone_login_email(_phone text) returns text
language sql stable security definer set search_path to 'public' as $$
  with d as (select right(regexp_replace(coalesce(_phone, ''), '\D', '', 'g'), 9) p)
  select coalesce(
    (select u.email from couriers c join auth.users u on u.id = c.user_id, d where c.network_kind = 'independant' and right(regexp_replace(c.phone, '\D', '', 'g'), 9) = d.p limit 1),
    (select u.email from carriers k join auth.users u on u.id = k.owner_user_id, d where right(regexp_replace(k.phone, '\D', '', 'g'), 9) = d.p limit 1))
$$;

do $$ declare f text; begin
  foreach f in array array['net_my_device()','net_set_my_device(text,boolean)','net_company_reset_device(uuid)','admin_set_prime_whatsapp(text)'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
grant execute on function public.prime_contact() to anon, authenticated;
revoke all on function public.net_phone_login_email(text) from public, anon, authenticated;
