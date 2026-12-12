-- =====================================================================
-- Vérification des nouveaux livreurs par l'administration (remplace le délai de 2 jours)
-- • Un nouveau livreur (indépendant ou ajouté par une entreprise) accède tout de suite à
--   l'application, mais ne reçoit AUCUNE commande tant que l'admin n'a pas validé son compte.
-- • Plus de permis de conduire : la CNI suffit. Selfie en direct avec la pièce obligatoire.
-- • Fenêtre de bienvenue (confettis) une seule fois après la validation.
-- Migration additive.
-- =====================================================================
alter table public.couriers add column if not exists verified_at timestamptz,
  add column if not exists verify_celebrated_at timestamptz;
-- livreurs déjà actifs : considérés comme vérifiés ; seul Jeremy ONANA (validé aujourd'hui) verra la fenêtre de bienvenue
update public.couriers set verified_at = coalesce(reviewed_at, created_at) where verified_at is null and status = 'active' and coalesce(network_status, 'actif') = 'actif';
update public.couriers set verify_celebrated_at = now() where verify_celebrated_at is null and verified_at is not null and id <> '1a94c75f-1e98-4135-9849-4df58f25e821';
-- fin du délai de 2 jours
drop trigger if exists couriers_active_from on public.couriers;
update public.couriers set active_from = null where active_from > now();
create or replace function public.courier_ready(c couriers) returns boolean language sql stable set search_path = public as $$
  select c.id is not null and c.status = 'active' and c.verified_at is not null
$$;
-- livreurs indépendants en attente : accès à l'application (sans commande)
update public.couriers set status = 'active' where network_kind = 'independant' and network_status = 'en_attente' and status = 'suspended';

-- validation par l'admin (livreur d'entreprise ou indépendant)
create or replace function public.admin_verify_courier(_courier uuid, _approve boolean, _note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers;
begin
  perform public.admin_guard('admin_verify_courier');
  select * into c from couriers where id = _courier;
  if c.id is null then raise exception 'Livreur introuvable.'; end if;
  if not _approve and length(btrim(coalesce(_note, ''))) < 3 then raise exception 'Indiquez le motif du refus.'; end if;
  if _approve then
    update couriers set verified_at = now(), verify_celebrated_at = null, status = 'active', reviewed_at = now(), review_note = nullif(btrim(coalesce(_note, '')), ''),
      network_status = case when network_kind = 'independant' then 'actif' else network_status end,
      code_verified_at = case when network_kind = 'independant' then coalesce(code_verified_at, now()) else code_verified_at end
    where id = c.id;
  else
    update couriers set verified_at = null, review_note = btrim(_note), reviewed_at = now(), availability = 'offline',
      status = case when network_kind = 'independant' then 'suspended' else status end,
      network_status = case when network_kind = 'independant' then 'refuse' else network_status end
    where id = c.id;
  end if;
  perform public.net_log(case when _approve then 'admin_verify_courier' else 'admin_reject_courier' end, 'courier', c.id, _note);
  return jsonb_build_object('ok', true);
end $$;
insert into admin_fn_sections (fn, sections) values ('admin_verify_courier', array['livreurs']) on conflict (fn) do update set sections = excluded.sections;
grant execute on function public.admin_verify_courier(uuid, boolean, text) to authenticated;
revoke execute on function public.admin_verify_courier(uuid, boolean, text) from anon;

-- application : statut de vérification + fenêtre de bienvenue une seule fois
create or replace function public.courier_verification() returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers := public.current_courier();
begin
  if c.id is null then return null; end if;
  return jsonb_build_object('verified', c.verified_at is not null, 'celebrate', c.verified_at is not null and c.verify_celebrated_at is null,
    'refused', c.network_status = 'refuse', 'note', c.review_note, 'first_name', coalesce(c.first_name, split_part(c.full_name, ' ', 1)));
end $$;
create or replace function public.courier_ack_verified() returns void language sql security definer set search_path = public as $$
  update couriers set verify_celebrated_at = now() where id = (public.current_courier()).id and verified_at is not null and verify_celebrated_at is null
$$;
grant execute on function public.courier_verification(), public.courier_ack_verified() to authenticated;
revoke execute on function public.courier_verification(), public.courier_ack_verified() from anon;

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
    array['id_front', 'id_back', 'selfie', 'imei_capture'],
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
    'active', 'offline', uid, docs->>'id_front', docs->>'id_back', 'independant', 'en_attente', mo, _p->>'momo_network', now(), 0, docs)
  returning id into cid;
  foreach d in array ids loop
    insert into delivery_tariffs (courier_id, district_id, price) values (cid, d, public.net_default_fee(d)) on conflict do nothing;
  end loop;
  update couriers set imei = regexp_replace(_p->>'imei', '\D', '', 'g') where user_id = uid and network_kind = 'independant';
  perform public.net_log('register_independent', 'courier', cid);
  return jsonb_build_object('ok', true, 'kind', 'independant');
end $function$

;
CREATE OR REPLACE FUNCTION public.admin_network_review(_kind text, _id uuid, _decision text, _note text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  perform public.admin_guard('admin_network_review');
  if _decision not in ('actif', 'suspendu', 'refuse') then raise exception 'Décision invalide.'; end if;
  if _decision = 'refuse' and length(btrim(coalesce(_note, ''))) < 3 then raise exception 'Indiquez le motif du refus.'; end if;
  if _kind = 'independant' then
    update couriers set network_status = _decision, review_note = nullif(btrim(coalesce(_note, '')), ''), reviewed_at = now(),
      status = case when _decision = 'actif' then 'active' else 'suspended' end,
      code_verified_at = case when _decision = 'actif' then coalesce(code_verified_at, now()) else code_verified_at end,
      verified_at = case when _decision = 'actif' then coalesce(verified_at, now()) else null end,
      availability = case when _decision = 'actif' then availability else 'offline' end
    where id = _id and network_kind = 'independant';
  elsif _kind = 'entreprise' then
    update carriers set network_status = _decision, review_note = nullif(btrim(coalesce(_note, '')), ''), reviewed_at = now(),
      is_active = (_decision = 'actif'), updated_at = now()
    where id = _id and network_status is not null;
    -- entreprise suspendue : ses livreurs ne reçoivent plus de courses
    if _decision <> 'actif' then update couriers set availability = 'offline' where carrier_id = _id; end if;
    if found and _decision = 'actif' then perform public.net_finish_upgrade(_id); end if;
  else raise exception 'Type de compte invalide.'; end if;
  if not found then raise exception 'Compte introuvable.'; end if;
  perform public.net_log('admin_review_' || _decision, _kind, _id, _note);
  insert into admin_activity (user_id, kind, target, label) values (auth.uid(), 'action', '/admin/reseau-livraison',
    'Réseau de livraison : compte ' || _kind || ' → ' || _decision);
end $function$

;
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
    if coalesce(_p->>'selfie_path', '') !~ ('^net/' || auth.uid()::text || '/') then raise exception 'Ajoutez le selfie du livreur tenant sa pièce d''identité (photo prise en direct).'; end if;
    insert into couriers (full_name, phone, city, districts, vehicle_type, vehicle_plate, status, availability, carrier_id, id_front_path, id_back_path,
      network_kind, network_status, pay_per_delivery, photo_url)
    values (left(btrim(_p->>'full_name'), 80), ph, k.city, '{}'::text[], veh,
      nullif(upper(btrim(coalesce(_p->>'vehicle_plate', ''))), ''), 'active', 'offline', k.id, _p->>'id_front_path', nullif(_p->>'id_back_path', ''),
      'entreprise', 'actif', 0, nullif(_p->>'photo_url', ''))
    returning id into cid;
    update couriers set network_docs = coalesce(network_docs, '{}'::jsonb) || jsonb_build_object('selfie', _p->>'selfie_path') where id = cid;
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
      -- nouveau téléphone : IMEI + capture obligatoires ; l'ancien est détaché, le téléphone du livreur sera relié à sa prochaine connexion
      if nullif(_p->>'imei_capture_path', '') is null then raise exception 'Ajoutez la capture d''écran de l''IMEI (*#06#) du nouveau téléphone du livreur.'; end if;
      update couriers set imei = regexp_replace(_p->>'imei', '\D', '', 'g'), bound_device_id = null, bound_device_label = null, bound_at = null where id = cid;
      insert into device_change_history (courier_id, old_device_id, old_label, old_imei, new_imei, capture_path, actor, changed_by)
      values (cid, ex.bound_device_id, ex.bound_device_label, ex.imei, regexp_replace(_p->>'imei', '\D', '', 'g'), _p->>'imei_capture_path', 'entreprise', auth.uid());
    end if;
    if coalesce(_p->>'selfie_path', '') ~ ('^net/' || auth.uid()::text || '/') then
      -- nouveau selfie : le livreur repasse en vérification par Amachia
      update couriers set network_docs = coalesce(network_docs, '{}'::jsonb) || jsonb_build_object('selfie', _p->>'selfie_path'), verified_at = null where id = cid;
    end if;
    if nullif(_p->>'imei_capture_path', '') is not null then
      update couriers set network_docs = coalesce(network_docs, '{}'::jsonb) || jsonb_build_object('imei_capture', _p->>'imei_capture_path') where id = cid;
    end if;
    perform public.net_log('company_edit_courier', 'courier', cid);
  end if;
  return jsonb_build_object('id', cid);
end $function$

;
CREATE OR REPLACE FUNCTION public.admin_security_tracker()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  perform public.admin_guard('admin_security_tracker');
  perform public.net_log('security_tracker_view', 'tracker', null, null);
  return jsonb_build_object(
    'couriers', coalesce((select jsonb_agg(x order by (x->>'open_alerts')::int desc, x->>'name') from (
      select jsonb_build_object('id', c.id, 'name', c.full_name, 'code', c.courier_code, 'photo', c.photo_url, 'city', c.city, 'phone', c.phone,
        'kind', coalesce(c.network_kind, case when c.carrier_id is null then 'independant' else 'entreprise' end),
        'company', (select name from carriers where id = c.carrier_id), 'status', c.status, 'network_status', c.network_status,
        'availability', c.availability, 'active_from', c.active_from, 'verified_at', c.verified_at, 'has_selfie', (c.network_docs->>'selfie') is not null, 'blocked_at', c.blocked_at, 'earnings_frozen', c.earnings_frozen,
        'device', c.bound_device_label, 'imei', c.imei, 'imei_capture', (c.network_docs->>'imei_capture') is not null,
        'key', (select k.level from courier_device_keys k where k.courier_id = c.id and k.revoked_at is null order by k.created_at desc limit 1),
        'last_seen', c.last_seen_at, 'last_loc_at', c.last_loc_at,
        'rep', public.courier_reputation(c.id),
        'open_alerts', (select count(*) from security_alerts a where a.courier_id = c.id and a.status <> 'close'),
        'open_incidents', (select count(*) from security_incidents i where i.courier_id = c.id and i.status <> 'clos')) x
      from couriers c where c.user_id is not null or c.network_kind is not null) t), '[]'::jsonb),
    'counts', jsonb_build_object('alerts', (select count(*) from security_alerts where status = 'nouvelle'),
      'incidents', (select count(*) from security_incidents where status <> 'clos'),
      'value_reviews', (select count(*) from delivery_requests where value_review and value_approved_at is null and status = 'en_attente')));
end $function$

;
