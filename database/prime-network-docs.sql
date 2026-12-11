-- Amachia Prime : dossier complet de documents à l'inscription (stockage privé net/<utilisateur>/)
-- Livreur indépendant : CNI recto + verso, permis recto + verso (moto / voiture), photo en tenant sa pièce.
-- Entreprise : RCCM, carte de contribuable (NIU), CNI du responsable recto + verso ; patente, statuts, plan de localisation facultatifs.
alter table public.couriers add column if not exists network_docs jsonb not null default '{}'::jsonb;
alter table public.carriers add column if not exists network_docs jsonb not null default '{}'::jsonb;

-- contrôle des documents : clés autorisées, chemins dans le dossier privé de l'utilisateur, obligatoires présents
create or replace function public.net_check_docs(_docs jsonb, _required text[], _allowed text[])
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare k text; v text; out_ jsonb := '{}'::jsonb; labels jsonb := '{"id_front":"le recto de votre CNI","id_back":"le verso de votre CNI","license_front":"le recto de votre permis de conduire","license_back":"le verso de votre permis de conduire","selfie":"la photo de vous tenant votre pièce","rccm":"le RCCM","niu":"la carte de contribuable (NIU)","manager_id_front":"le recto de la CNI du responsable","manager_id_back":"le verso de la CNI du responsable"}'::jsonb;
begin
  for k, v in select key, value from jsonb_each_text(coalesce(_docs, '{}'::jsonb)) loop
    if k = any(_allowed) and nullif(v, '') is not null then
      if v !~ ('^net/' || auth.uid()::text || '/') then raise exception 'Document invalide : renvoyez le fichier.'; end if;
      out_ := out_ || jsonb_build_object(k, v);
    end if;
  end loop;
  foreach k in array _required loop
    if out_->>k is null then raise exception 'Ajoutez %.', coalesce(labels->>k, k); end if;
  end loop;
  return out_;
end $$;
revoke execute on function public.net_check_docs(jsonb, text[], text[]) from public, anon, authenticated;

create or replace function public.net_register_independent(_p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); ph text := public.net_phone9(_p->>'phone'); mo text := public.net_phone9(_p->>'momo_number');
  veh text := _p->>'transport'; ids bigint[]; cid uuid; d bigint; docs jsonb;
begin
  if uid is null then raise exception 'Connectez-vous d''abord (vérification de votre e-mail).'; end if;
  perform public.net_throttle('register', 5, interval '1 hour');
  if exists (select 1 from couriers where user_id = uid) or exists (select 1 from carriers where owner_user_id = uid) then
    raise exception 'Un compte Amachia Prime existe déjà pour cet e-mail.';
  end if;
  if coalesce((_p->>'consent')::boolean, false) is not true then raise exception 'Vous devez accepter le traitement de vos données personnelles.'; end if;
  if length(btrim(coalesce(_p->>'full_name', ''))) < 3 then raise exception 'Indiquez votre nom complet.'; end if;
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
  insert into couriers (full_name, phone, email, photo_url, city, districts, vehicle_type, vehicle_plate, status, availability, user_id,
    id_front_path, id_back_path, network_kind, network_status, momo_number, momo_network, consent_at, pay_per_delivery, network_docs)
  values (left(btrim(_p->>'full_name'), 80), ph, nullif(lower(btrim(coalesce(_p->>'email', ''))), ''), nullif(_p->>'photo_url', ''),
    btrim(_p->>'city'), array(select name from cm_districts where id = any(ids)), veh, nullif(upper(btrim(coalesce(_p->>'vehicle_plate', ''))), ''),
    'suspended', 'offline', uid, docs->>'id_front', docs->>'id_back', 'independant', 'en_attente', mo, _p->>'momo_network', now(), 0, docs)
  returning id into cid;
  foreach d in array ids loop
    insert into delivery_tariffs (courier_id, district_id, price) values (cid, d, null) on conflict do nothing;
  end loop;
  perform public.net_log('register_independent', 'courier', cid);
  return jsonb_build_object('ok', true, 'kind', 'independant');
end $$;

create or replace function public.net_register_company(_p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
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
  if length(btrim(coalesce(_p->>'manager_name', ''))) < 3 then raise exception 'Indiquez le nom du responsable.'; end if;
  if ph !~ '^6\d{8}$' then raise exception 'Numéro de téléphone invalide (9 chiffres, commence par 6).'; end if;
  if em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Adresse e-mail invalide.'; end if;
  if mo !~ '^6\d{8}$' then raise exception 'Numéro Mobile Money / Orange Money invalide.'; end if;
  if coalesce(_p->>'momo_network', '') not in ('mtn', 'orange') then raise exception 'Choisissez MTN Mobile Money ou Orange Money.'; end if;
  docs := public.net_check_docs(coalesce(_p->'docs', '{}'::jsonb),
    array['rccm', 'niu', 'manager_id_front', 'manager_id_back'],
    array['rccm', 'niu', 'manager_id_front', 'manager_id_back', 'patente', 'statuts', 'localisation']);
  if exists (select 1 from carriers where lower(btrim(name)) = lower(btrim(_p->>'company_name'))) then raise exception 'Une entreprise porte déjà ce nom sur Amachia Prime.'; end if;
  ids := public.net_check_districts(_p->>'city', array(select jsonb_array_elements_text(coalesce(_p->'districts', '[]'))::bigint));
  insert into carriers (name, logo_url, contact_name, phone, email, city, cities, is_active, owner_user_id, rccm_niu, manager_name,
    momo_number, momo_network, network_status, consent_at, rccm_path, network_docs)
  values (left(btrim(_p->>'company_name'), 80), nullif(_p->>'logo_url', ''), left(btrim(_p->>'manager_name'), 80), ph, em, btrim(_p->>'city'),
    array[btrim(_p->>'city')], false, uid, upper(btrim(_p->>'rccm_niu')), left(btrim(_p->>'manager_name'), 80), mo, _p->>'momo_network', 'en_attente', now(),
    docs->>'rccm', docs)
  returning id into kid;
  foreach d in array ids loop
    insert into delivery_tariffs (carrier_id, district_id, price) values (kid, d, null) on conflict do nothing;
  end loop;
  perform public.net_log('register_company', 'carrier', kid);
  return jsonb_build_object('ok', true, 'kind', 'entreprise');
end $$;

-- compléter / remplacer un document depuis l'espace (compte en attente, suspendu ou refusé) ; un compte actif passe par Amachia
create or replace function public.net_update_docs(_docs jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers := public.net_my_courier(); k carriers := public.net_my_carrier(); d jsonb;
begin
  if c.id is null and k.id is null then raise exception 'Compte introuvable.'; end if;
  perform public.net_throttle('docs', 30, interval '1 hour');
  if c.id is not null then
    if c.network_status = 'actif' then raise exception 'Votre compte est validé : contactez Amachia pour changer un document.'; end if;
    d := public.net_check_docs(_docs, '{}', array['id_front', 'id_back', 'license_front', 'license_back', 'selfie']);
    update couriers set network_docs = network_docs || d, id_front_path = coalesce(d->>'id_front', id_front_path), id_back_path = coalesce(d->>'id_back', id_back_path),
      network_status = case when network_status = 'refuse' then 'en_attente' else network_status end where id = c.id;
    perform public.net_log('update_docs', 'courier', c.id, (select string_agg(x, ',') from jsonb_object_keys(d) x));
  else
    if k.network_status = 'actif' then raise exception 'Votre entreprise est validée : contactez Amachia pour changer un document.'; end if;
    d := public.net_check_docs(_docs, '{}', array['rccm', 'niu', 'manager_id_front', 'manager_id_back', 'patente', 'statuts', 'localisation']);
    update carriers set network_docs = network_docs || d, rccm_path = coalesce(d->>'rccm', rccm_path),
      network_status = case when network_status = 'refuse' then 'en_attente' else network_status end, updated_at = now() where id = k.id;
    perform public.net_log('update_docs', 'carrier', k.id, (select string_agg(x, ',') from jsonb_object_keys(d) x));
  end if;
  return public.net_me();
end $$;
revoke execute on function public.net_update_docs(jsonb) from public, anon;
grant execute on function public.net_update_docs(jsonb) to authenticated;

-- liste des documents fournis (clés seulement, jamais les chemins) dans « Mon compte »
create or replace function public.net_my_docs()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce((select jsonb_agg(x) from jsonb_object_keys(coalesce((public.net_my_courier()).network_docs, (public.net_my_carrier()).network_docs, '{}'::jsonb)) x), '[]'::jsonb)
$$;
revoke execute on function public.net_my_docs() from public, anon;
grant execute on function public.net_my_docs() to authenticated;

-- admin : document précis (clé), accès journalisé
create or replace function public.admin_network_doc(_kind text, _id uuid, _side text default 'front')
returns text language plpgsql security definer set search_path = public as $$
declare p text;
begin
  perform public.admin_guard('admin_network_doc');
  if _kind = 'entreprise' then select coalesce(network_docs->>_side, case when _side in ('front', 'rccm') then rccm_path end) into p from carriers where id = _id;
  else select coalesce(network_docs->>_side, case when _side in ('front', 'id_front') then id_front_path when _side in ('back', 'id_back') then id_back_path end) into p from couriers where id = _id; end if;
  if p is null then raise exception 'Document introuvable.'; end if;
  perform public.net_log('admin_view_doc', _kind, _id, _side);
  return p;
end $$;

-- admin : liste des documents fournis par compte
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
      'status', c.network_status, 'transport', c.vehicle_type, 'vehicle_plate', c.vehicle_plate, 'momo', c.momo_number, 'momo_network', c.momo_network,
      'photo_url', c.photo_url, 'has_id', c.id_front_path is not null, 'has_id_back', c.id_back_path is not null, 'docs', coalesce((select jsonb_agg(x) from jsonb_object_keys(c.network_docs) x), '[]'::jsonb), 'created_at', c.created_at,
      'review_note', c.review_note, 'available', c.availability <> 'offline', 'courier_code', c.courier_code,
      'tariffs', (select count(*) from delivery_tariffs t where t.courier_id = c.id and t.price is not null),
      'stats', public.net_stats(c.id, null, since)) x
    from couriers c where c.network_kind = 'independant'
      and (_status is null or c.network_status = _status) and (_kind is null or _kind = 'independant')
    union all
    select jsonb_build_object('kind', 'entreprise', 'id', k.id, 'name', k.name, 'phone', k.phone, 'email', k.email, 'city', k.city,
      'status', k.network_status, 'rccm_niu', k.rccm_niu, 'manager_name', k.manager_name, 'momo', k.momo_number, 'momo_network', k.momo_network,
      'logo_url', k.logo_url, 'has_rccm', k.rccm_path is not null, 'docs', coalesce((select jsonb_agg(x) from jsonb_object_keys(k.network_docs) x), '[]'::jsonb), 'created_at', k.created_at, 'review_note', k.review_note,
      'couriers', (select count(*) from couriers where carrier_id = k.id),
      'tariffs', (select count(*) from delivery_tariffs t where t.carrier_id = k.id and t.price is not null),
      'stats', public.net_stats(null, k.id, since))
    from carriers k where k.network_status is not null
      and (_status is null or k.network_status = _status) and (_kind is null or _kind = 'entreprise')) s), '[]'::jsonb);
end $function$;
