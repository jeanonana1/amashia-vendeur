-- =====================================================================================
-- Amachia Prime : contrôle de l'IMEI (ajouts uniquement)
--  * capture d'écran *#06# obligatoire à l'inscription d'un indépendant et à l'ajout d'un livreur d'entreprise
--  * IMEI obligatoire à l'inscription de l'indépendant
--  * cohérence IMEI ↔ marque du téléphone : les 8 premiers chiffres (TAC) désignent la marque ;
--    si la marque ne correspond pas au téléphone détecté par l'application, connexion refusée.
--    Référentiel imei_tac (TAC → marque, modèle) : vide tant qu'il n'est pas importé → contrôle « inconnu » (non bloquant).
-- =====================================================================================
create table if not exists public.imei_tac (tac text primary key, brand text not null, model text, source text, updated_at timestamptz not null default now());
alter table public.imei_tac enable row level security;
revoke all on public.imei_tac from anon, authenticated;

-- marque « simplifiée » pour comparer (Redmi/POCO = Xiaomi, HMD = Nokia…)
create or replace function public.phone_brand_norm(_b text) returns text
language sql immutable as $$
  select case
    when b ~ '(xiaomi|redmi|poco)' then 'xiaomi'
    when b ~ '(nokia|hmd)' then 'nokia'
    when b ~ '(huawei|honor)' then case when b ~ 'honor' then 'honor' else 'huawei' end
    when b ~ '(oneplus)' then 'oneplus'
    when b ~ '(motorola|lenovo)' then 'motorola'
    when b ~ 'samsung' then 'samsung'
    when b ~ 'apple|iphone' then 'apple'
    when b ~ 'tecno' then 'tecno' when b ~ 'infinix' then 'infinix' when b ~ 'itel' then 'itel'
    when b ~ 'oppo' then 'oppo' when b ~ 'realme' then 'realme' when b ~ 'vivo' then 'vivo' when b ~ 'google|pixel' then 'google'
    else nullif(regexp_replace(b, '[^a-z0-9]', '', 'g'), '') end
  from (select lower(coalesce(_b, '')) b) x
$$;

-- true : l'IMEI correspond à la marque ; false : autre marque ; null : impossible à vérifier (TAC inconnu ou marque absente)
create or replace function public.imei_brand_ok(_imei text, _manufacturer text) returns boolean
language sql stable security definer set search_path to 'public' as $$
  select case when t.brand is null or public.phone_brand_norm(_manufacturer) is null then null
              else public.phone_brand_norm(t.brand) = public.phone_brand_norm(_manufacturer) end
  from (select (select brand from imei_tac where tac = left(regexp_replace(coalesce(_imei, ''), '\D', '', 'g'), 8)) brand) t
$$;
revoke all on function public.imei_brand_ok(text, text) from public, anon, authenticated;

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
    array['id_front', 'id_back', 'selfie', 'imei_capture'] || case when veh not in ('velo', 'pied') then array['license_front', 'license_back'] else '{}'::text[] end,
    array['id_front', 'id_back', 'license_front', 'license_back', 'selfie', 'imei_capture']);
  -- IMEI du téléphone de travail : obligatoire, contrôlé (15 chiffres, clé de Luhn), unique, avec sa capture d'écran *#06#
  if not public.imei_valid(_p->>'imei') then raise exception 'IMEI invalide : recopiez les 15 chiffres affichés en tapant *#06#.'; end if;
  if exists (select 1 from couriers where imei = regexp_replace(_p->>'imei', '\D', '', 'g')) then raise exception 'Cet IMEI est déjà relié à un autre livreur.'; end if;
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
  update couriers set imei = regexp_replace(_p->>'imei', '\D', '', 'g') where user_id = uid and network_kind = 'independant';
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
  if nullif(_p->>'imei_capture_path', '') is not null and (_p->>'imei_capture_path') !~ ('^net/' || auth.uid()::text || '/') then raise exception 'Capture d''écran de l''IMEI invalide.'; end if;
  if cid is null and nullif(_p->>'imei_capture_path', '') is null then raise exception 'Ajoutez la capture d''écran de l''IMEI (*#06#) du téléphone du livreur.'; end if;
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
    update couriers set imei = regexp_replace(_p->>'imei', '\D', '', 'g'), network_docs = coalesce(network_docs, '{}'::jsonb) || jsonb_build_object('imei_capture', _p->>'imei_capture_path') where id = cid;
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
    if nullif(_p->>'imei_capture_path', '') is not null then
      update couriers set network_docs = coalesce(network_docs, '{}'::jsonb) || jsonb_build_object('imei_capture', _p->>'imei_capture_path') where id = cid;
    end if;
    perform public.net_log('company_edit_courier', 'courier', cid);
  end if;
  return jsonb_build_object('id', cid);
end $function$;

CREATE OR REPLACE FUNCTION public.courier_register_phone(_info jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare c couriers := current_courier(); dev text := left(btrim(coalesce(_info->>'device_id', '')), 64); ph courier_phones;
  lbl text := nullif(btrim(concat_ws(' ', nullif(_info->>'manufacturer', ''), nullif(_info->>'model', ''))), '');
begin
  if c.id is null then return jsonb_build_object('ok', false); end if;
  if dev = '' then return jsonb_build_object('ok', false); end if;
  if c.bound_device_id is not null and c.bound_device_id <> dev then
    return jsonb_build_object('ok', false, 'blocked', true, 'model', coalesce(c.bound_device_label, 'un autre téléphone'), 'company', c.carrier_id is not null);
  end if;
  -- IMEI enregistré d'une autre marque que ce téléphone : connexion refusée
  if c.imei is not null and public.imei_brand_ok(c.imei, _info->>'manufacturer') is false then
    return jsonb_build_object('ok', false, 'blocked', true, 'reason', 'imei_mismatch', 'model', coalesce(lbl, 'ce téléphone'),
      'imei_brand', (select brand from imei_tac where tac = left(c.imei, 8)), 'company', c.carrier_id is not null);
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
end $function$;

CREATE OR REPLACE FUNCTION public.courier_set_imei(_device_id text, _imei text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare c couriers := current_courier(); d text := regexp_replace(coalesce(_imei, ''), '\D', '', 'g');
begin
  if c.id is null then raise exception 'Compte livreur non activé.'; end if;
  if c.carrier_id is not null and c.imei is not null then raise exception 'Seule votre entreprise peut modifier l''IMEI de votre téléphone.'; end if;
  if not imei_valid(d) then raise exception 'IMEI invalide : il doit comporter 15 chiffres (composez *#06# pour l''afficher).'; end if;
  if exists (select 1 from couriers where imei = d and id <> c.id) then raise exception 'Cet IMEI est déjà relié à un autre livreur.'; end if;
  if public.imei_brand_ok(d, (select manufacturer from courier_phones where courier_id = c.id and device_id = left(_device_id, 64))) is false then
    raise exception 'Cet IMEI appartient à un téléphone % : il ne correspond pas à ce téléphone. Tapez *#06# sur ce téléphone et recopiez le numéro affiché.', (select brand from imei_tac where tac = left(d, 8));
  end if;
  update courier_phones set imei = d where courier_id = c.id and device_id = left(_device_id, 64);
  if not found then raise exception 'Téléphone non enregistré : relancez l''application.'; end if;
  update couriers set imei = d where id = c.id;
  return jsonb_build_object('ok', true);
end $function$;
