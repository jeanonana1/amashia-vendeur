-- =====================================================================
-- Amachia Prime — Sécurité de la remise du colis, étape 1
-- QR à usage unique + code de secours, vérification CÔTÉ SERVEUR du
-- livreur assigné, confirmation finale par l'expéditeur, bouton
-- « Ce n'est pas le bon livreur », registres append-only.
-- Migration ADDITIVE : aucune donnée supprimée. Les envois déjà en cours
-- gardent l'ancien fonctionnement (handover_required = false).
-- =====================================================================

-- 1) Champs ajoutés aux envois ------------------------------------------
alter table public.delivery_requests
  add column if not exists handover_required boolean not null default false,
  add column if not exists pickup_status text not null default 'attente',
  add column if not exists pickup_token_hash text,
  add column if not exists pickup_otp_hash text,
  add column if not exists pickup_codes_salt text,
  add column if not exists pickup_codes_exp timestamptz,
  add column if not exists pickup_code_fails integer not null default 0,
  add column if not exists pickup_verified_at timestamptz,
  add column if not exists pickup_verified_by uuid,
  add column if not exists pickup_verified_method text,
  add column if not exists pickup_confirmed_at timestamptz,
  add column if not exists pickup_alert_at timestamptz,
  add column if not exists pickup_alert_kind text;
-- les NOUVEAUX envois passent obligatoirement par la remise sécurisée
alter table public.delivery_requests alter column handover_required set default true;

do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'delivery_requests_pickup_status_chk') then
    alter table public.delivery_requests add constraint delivery_requests_pickup_status_chk
      check (pickup_status in ('attente', 'verifie', 'confirme', 'bloque'));
  end if;
end $$;

-- 2) Registre des remises (append-only) -----------------------------------
create table if not exists public.handover_events (
  id bigint generated always as identity primary key,
  request_id uuid not null,
  courier_id uuid,              -- pas de clé étrangère : la trace reste même si le compte disparaît
  courier_name text,
  actor_user uuid,
  type text not null,           -- scan_ok, otp_ok, scan_wrong_driver, wrong_device, code_invalid, too_many_attempts, pickup_confirmed, refused_by_user, codes_issued
  method text,                  -- qr, code
  lat double precision, lng double precision, accuracy integer,
  device_id text,
  photo_path text,
  detail jsonb,
  created_at timestamptz not null default now()
);
create index if not exists handover_events_req_idx on public.handover_events (request_id, created_at);
alter table public.handover_events enable row level security;

-- 3) Alertes de sécurité ----------------------------------------------------
create table if not exists public.security_alerts (
  id bigint generated always as identity primary key,
  request_id uuid,
  courier_id uuid,
  kind text not null,           -- mauvais_livreur, mauvais_appareil, trop_tentatives, refus_utilisateur, scan_hors_zone, fausse_position
  status text not null default 'nouvelle' check (status in ('nouvelle', 'en_examen', 'close')),
  detail jsonb,
  created_at timestamptz not null default now(),
  reviewed_by uuid, reviewed_at timestamptz, review_note text
);
create index if not exists security_alerts_status_idx on public.security_alerts (status, created_at desc);
alter table public.security_alerts enable row level security;

-- Aucune modification ni suppression du registre des remises ; les alertes ne se suppriment jamais
-- (seul leur statut d'examen change, par l'administration).
create or replace function public.handover_append_only() returns trigger language plpgsql as $$
begin
  raise exception 'Registre de sécurité : les enregistrements ne peuvent être ni modifiés ni supprimés.';
end $$;
drop trigger if exists handover_events_no_change on public.handover_events;
create trigger handover_events_no_change before update or delete on public.handover_events
  for each row execute function public.handover_append_only();
drop trigger if exists handover_events_no_truncate on public.handover_events;
create trigger handover_events_no_truncate before truncate on public.handover_events
  for each statement execute function public.handover_append_only();
drop trigger if exists security_alerts_no_delete on public.security_alerts;
create trigger security_alerts_no_delete before delete on public.security_alerts
  for each row execute function public.handover_append_only();
drop trigger if exists security_alerts_no_truncate on public.security_alerts;
create trigger security_alerts_no_truncate before truncate on public.security_alerts
  for each statement execute function public.handover_append_only();

revoke all on public.handover_events, public.security_alerts from anon, authenticated;

-- 4) Outils internes -----------------------------------------------------------
create or replace function public.handover_hash(_salt text, _secret text) returns text
language sql immutable set search_path = public as $$
  select encode(extensions.digest(coalesce(_salt, '') || ':' || coalesce(_secret, ''), 'sha256'), 'hex')
$$;

create or replace function public.handover_log(_r delivery_requests, _c couriers, _type text, _method text, _info jsonb, _detail jsonb default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  insert into handover_events (request_id, courier_id, courier_name, actor_user, type, method, lat, lng, accuracy, device_id, photo_path, detail)
  values (_r.id, _c.id, _c.full_name, auth.uid(), _type, _method,
    nullif(_info->>'lat', '')::float8, nullif(_info->>'lng', '')::float8, nullif(_info->>'accuracy', '')::numeric::int,
    left(nullif(_info->>'device_id', ''), 64), left(nullif(_info->>'photo', ''), 300), _detail);
end $$;

create or replace function public.handover_alert(_r delivery_requests, _courier uuid, _kind text, _detail jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  insert into security_alerts (request_id, courier_id, kind, detail) values (_r.id, _courier, _kind, _detail);
  update delivery_requests set pickup_alert_at = now(), pickup_alert_kind = _kind, updated_at = now() where id = _r.id;
end $$;

revoke all on function public.handover_log(delivery_requests, couriers, text, text, jsonb, jsonb) from public, anon, authenticated;
revoke all on function public.handover_alert(delivery_requests, uuid, text, jsonb) from public, anon, authenticated;

-- 5) Expéditeur : obtenir le QR et le code de secours ------------------------
-- Seul le compte qui a passé la commande (y compris un compte « sans inscription »,
-- dont la clé reste dans le navigateur qui a commandé) peut les obtenir.
-- Chaque appel crée de NOUVEAUX codes et invalide les précédents. Les codes ne sont
-- jamais stockés en clair : seule leur empreinte est gardée.
create or replace function public.net_handover_codes(_code text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r delivery_requests; tok text; otp text; salt text; exp timestamptz := now() + interval '15 minutes';
begin
  select * into r from delivery_requests where tracking_code = upper(btrim(coalesce(_code, ''))) and sender_user_id = auth.uid() for update;
  if r.id is null then raise exception 'Envoi introuvable.'; end if;
  if not r.handover_required then raise exception 'Cet envoi n''utilise pas la remise par QR code.'; end if;
  if r.status <> 'accepte' or r.courier_id is null then raise exception 'Le QR code s''affiche quand un livreur a accepté la course.'; end if;
  if r.pickup_status = 'bloque' then raise exception 'Remise bloquée : l''équipe Amachia Prime examine la situation.'; end if;
  if r.pickup_status <> 'attente' then raise exception 'Le livreur est déjà vérifié : confirmez la remise.'; end if;
  perform public.net_throttle('handover_codes', 30, interval '1 hour');
  tok := translate(encode(extensions.gen_random_bytes(18), 'base64'), '+/=', '-_');
  otp := lpad(((('x' || encode(extensions.gen_random_bytes(4), 'hex'))::bit(32)::bigint % 1000000))::text, 6, '0');
  salt := encode(extensions.gen_random_bytes(12), 'hex');
  update delivery_requests set pickup_token_hash = public.handover_hash(salt, tok), pickup_otp_hash = public.handover_hash(salt, otp),
    pickup_codes_salt = salt, pickup_codes_exp = exp, pickup_code_fails = 0, updated_at = now() where id = r.id;
  return jsonb_build_object('qr', 'AMP1|' || r.tracking_code || '|' || tok, 'otp', otp, 'expires_at', exp);
end $$;

-- 6) Livreur : vérification au scan du QR ou à la saisie du code ---------------
-- _method = 'qr' (secret = contenu du QR) ou 'code' (secret = code à 6 chiffres, avec le code AP-…)
-- _info = { device_id, lat, lng, accuracy, mock }
create or replace function public.net_handover_verify(_method text, _secret text, _tracking text default null, _info jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers := public.net_courier_self(); r delivery_requests; trk text; sec text; ok boolean; dev text := left(nullif(_info->>'device_id', ''), 64);
begin
  if c.id is null then raise exception 'Connectez-vous à votre compte livreur Amachia Prime.'; end if;
  perform public.net_throttle('handover_verify', 12, interval '10 minutes');
  if _method = 'qr' then
    if coalesce(_secret, '') !~ '^AMP1\|AP-[A-Z0-9]{6}\|[A-Za-z0-9_-]{20,40}$' then
      return jsonb_build_object('ok', false, 'reason', 'qr_inconnu', 'message', 'Ce QR code n''est pas un QR de remise Amachia Prime.');
    end if;
    trk := split_part(_secret, '|', 2); sec := split_part(_secret, '|', 3);
  elsif _method = 'code' then
    trk := upper(btrim(coalesce(_tracking, ''))); sec := regexp_replace(coalesce(_secret, ''), '\D', '', 'g');
    if sec !~ '^\d{6}$' then return jsonb_build_object('ok', false, 'reason', 'code_format', 'message', 'Le code de remise a 6 chiffres.'); end if;
  else
    raise exception 'Méthode inconnue.';
  end if;

  select * into r from delivery_requests where tracking_code = trk for update;
  if r.id is null or not r.handover_required then
    return jsonb_build_object('ok', false, 'reason', 'introuvable', 'message', 'Envoi introuvable.');
  end if;
  if r.status <> 'accepte' or r.pickup_status <> 'attente' then
    return jsonb_build_object('ok', false, 'reason', 'hors_mission', 'message', case when r.pickup_status = 'bloque' then 'Remise bloquée : l''équipe Amachia Prime examine la situation.' when r.pickup_status = 'verifie' then 'Livreur déjà vérifié : l''expéditeur doit confirmer la remise sur son téléphone.' else 'Cette course n''est pas en attente de prise en charge.' end);
  end if;

  -- le code doit être valide, non expiré, non utilisé
  ok := r.pickup_codes_exp is not null and r.pickup_codes_exp > now()
    and public.handover_hash(r.pickup_codes_salt, sec) = case when _method = 'qr' then r.pickup_token_hash else r.pickup_otp_hash end;
  if not ok then
    perform public.handover_log(r, c, 'code_invalid', _method, _info, jsonb_build_object('assigned', r.courier_id = c.id));
    update delivery_requests set pickup_code_fails = pickup_code_fails + 1, updated_at = now() where id = r.id returning * into r;
    if r.pickup_code_fails >= 5 then
      -- trop d'essais : les codes sont annulés, l'expéditeur doit en afficher de nouveaux
      update delivery_requests set pickup_token_hash = null, pickup_otp_hash = null, pickup_codes_exp = null, pickup_code_fails = 0 where id = r.id;
      perform public.handover_log(r, c, 'too_many_attempts', _method, _info, null);
      perform public.handover_alert(r, c.id, 'trop_tentatives', jsonb_build_object('courier', c.full_name, 'courier_code', c.courier_code, 'assigned', r.courier_id = c.id));
    end if;
    return jsonb_build_object('ok', false, 'reason', 'code_invalide', 'message', case when r.pickup_codes_exp is not null and r.pickup_codes_exp <= now() then 'Code expiré : demandez à l''expéditeur d''afficher un nouveau code.' else 'Code incorrect ou déjà utilisé.' end);
  end if;

  -- code valide : il est aussitôt détruit (usage unique, anti-rejeu)
  update delivery_requests set pickup_token_hash = null, pickup_otp_hash = null, pickup_codes_exp = null, pickup_code_fails = 0, updated_at = now() where id = r.id;

  -- la personne qui scanne n'est PAS le livreur assigné
  if r.courier_id is distinct from c.id then
    perform public.handover_log(r, c, 'scan_wrong_driver', _method, _info, jsonb_build_object('assigned_courier', r.courier_id));
    perform public.handover_alert(r, c.id, 'mauvais_livreur', jsonb_build_object('courier', c.full_name, 'courier_code', c.courier_code, 'method', _method));
    return jsonb_build_object('ok', false, 'reason', 'mauvais_livreur', 'message', 'Vous n''êtes pas le livreur assigné à cet envoi. L''expéditeur et Amachia Prime sont prévenus.');
  end if;

  -- bon livreur, mais pas depuis son téléphone autorisé
  if dev is null or (c.bound_device_id is not null and c.bound_device_id <> dev) then
    perform public.handover_log(r, c, 'wrong_device', _method, _info, jsonb_build_object('bound', c.bound_device_label));
    perform public.handover_alert(r, c.id, 'mauvais_appareil', jsonb_build_object('courier', c.full_name, 'courier_code', c.courier_code, 'device', dev));
    return jsonb_build_object('ok', false, 'reason', 'mauvais_appareil', 'message', 'Validation refusée : elle n''est possible que depuis votre téléphone autorisé. Amachia Prime est prévenu.');
  end if;

  update delivery_requests set pickup_status = 'verifie', pickup_verified_at = now(), pickup_verified_by = c.id, pickup_verified_method = _method, updated_at = now() where id = r.id;
  perform public.handover_log(r, c, case when _method = 'qr' then 'scan_ok' else 'otp_ok' end, _method, _info, null);
  perform public.net_req_event(r.id, 'accepte', 'Livreur vérifié sur place — en attente de la confirmation de l''expéditeur');
  return jsonb_build_object('ok', true, 'message', 'Vous êtes bien le livreur de cet envoi. L''expéditeur doit maintenant confirmer la remise du colis sur son téléphone.', 'tracking_code', r.tracking_code);
end $$;

-- 7) Expéditeur : « Je confirme remettre le colis » ------------------------------
create or replace function public.net_handover_confirm(_code text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r delivery_requests; c couriers;
begin
  select * into r from delivery_requests where tracking_code = upper(btrim(coalesce(_code, ''))) and sender_user_id = auth.uid() for update;
  if r.id is null then raise exception 'Envoi introuvable.'; end if;
  if r.status <> 'accepte' or r.pickup_status <> 'verifie' or r.pickup_verified_by is distinct from r.courier_id then
    raise exception 'Le livreur doit d''abord scanner votre QR code (ou saisir votre code de remise).';
  end if;
  if r.pickup_verified_at < now() - interval '30 minutes' then
    update delivery_requests set pickup_status = 'attente', pickup_verified_at = null, pickup_verified_by = null, updated_at = now() where id = r.id;
    raise exception 'La vérification a expiré : faites scanner à nouveau votre QR code.';
  end if;
  select * into c from couriers where id = r.courier_id;
  update delivery_requests set status = 'en_route', picked_at = now(), pickup_status = 'confirme', pickup_confirmed_at = now(), updated_at = now() where id = r.id;
  perform public.handover_log(r, c, 'pickup_confirmed', r.pickup_verified_method, '{}'::jsonb, null);
  perform public.net_req_event(r.id, 'en_route', 'Colis remis au livreur, confirmé par l''expéditeur — en route vers le destinataire');
  return public.net_request_track(r.tracking_code);
end $$;

-- 8) Expéditeur : « Ce n'est pas le bon livreur » ----------------------------------
create or replace function public.net_handover_refuse(_code text, _note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r delivery_requests; c couriers;
begin
  select * into r from delivery_requests where tracking_code = upper(btrim(coalesce(_code, ''))) and sender_user_id = auth.uid() for update;
  if r.id is null then raise exception 'Envoi introuvable.'; end if;
  if r.status <> 'accepte' then raise exception 'Cet envoi n''est plus en attente de prise en charge.'; end if;
  perform public.net_throttle('handover_refuse', 5, interval '1 hour');
  select * into c from couriers where id = r.courier_id;
  update delivery_requests set pickup_status = 'bloque', pickup_token_hash = null, pickup_otp_hash = null, pickup_codes_exp = null, updated_at = now() where id = r.id;
  perform public.handover_log(r, c, 'refused_by_user', null, '{}'::jsonb, jsonb_build_object('note', left(nullif(btrim(coalesce(_note, '')), ''), 300)));
  perform public.handover_alert(r, c.id, 'refus_utilisateur', jsonb_build_object('courier', c.full_name, 'courier_code', c.courier_code, 'note', left(nullif(btrim(coalesce(_note, '')), ''), 300)));
  perform public.net_req_event(r.id, 'accepte', 'Remise bloquée par l''expéditeur : « ce n''est pas le bon livreur » — Amachia Prime examine');
  return public.net_request_track(r.tracking_code);
end $$;

grant execute on function public.net_handover_codes(text), public.net_handover_verify(text, text, text, jsonb),
  public.net_handover_confirm(text), public.net_handover_refuse(text, text) to authenticated;
revoke execute on function public.net_handover_codes(text), public.net_handover_verify(text, text, text, jsonb),
  public.net_handover_confirm(text), public.net_handover_refuse(text, text) from anon;

-- 9) Le livreur ne peut plus déclarer seul « Colis récupéré » ------------------------
create or replace function public.net_request_progress(_id uuid, _status text)
returns jsonb language plpgsql security definer set search_path = public as $function$
declare c couriers := public.net_courier_self(); r delivery_requests;
begin
  select * into r from delivery_requests where id = _id for update;
  if c.id is null or r.id is null or r.courier_id is distinct from c.id then raise exception 'Cette course ne vous est pas attribuée.'; end if;
  if _status = 'en_route' and r.status = 'accepte' then
    if r.handover_required then
      raise exception 'Scannez le QR code de l''expéditeur (ou saisissez son code de remise) : c''est lui qui confirme ensuite la remise du colis.';
    end if;
    update delivery_requests set status = 'en_route', picked_at = now(), updated_at = now() where id = r.id;
    perform public.net_req_event(r.id, 'en_route', 'Colis récupéré, en route vers le destinataire');
  elsif _status = 'livre' and r.status = 'en_route' then
    update delivery_requests set status = 'livre', delivered_at = now(), updated_at = now() where id = r.id;
    perform public.net_req_event(r.id, 'livre', 'Colis remis au destinataire');
  else
    raise exception 'Étape invalide : la course doit d''abord être récupérée, puis livrée.';
  end if;
  return jsonb_build_object('ok', true);
end $function$;

-- 10) État de la remise visible par l'expéditeur et le livreur assigné ----------------
create or replace function public.net_request_json(r delivery_requests, _full boolean)
 RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
AS $function$
  select jsonb_build_object('tracking_code', r.tracking_code, 'status', r.status, 'price', r.price, 'parcel_size', r.parcel_size,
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
        'eta_min', case when r.status = 'accepte' then public.net_eta_min(public.net_km(r.pickup_lat, r.pickup_lng, cp.lat, cp.lng), c.vehicle_type) end) end,
    'location_shared', r.pickup_lat is not null,
    'events', (select jsonb_agg(jsonb_build_object('status', e.status, 'label', e.label, 'at', e.at) order by e.at) from delivery_request_events e where e.request_id = r.id))
    || case when _full then jsonb_build_object('sender_name', r.sender_name, 'recipient_name', r.recipient_name, 'recipient_phone', r.recipient_phone,
         'pickup_address', r.pickup_address, 'pickup_lat', r.pickup_lat, 'pickup_lng', r.pickup_lng, 'pickup_loc_at', r.pickup_loc_at, 'dropoff_address', r.dropoff_address, 'parcel_description', r.parcel_description, 'parcel_photo', r.parcel_photo, 'note', r.note,
         'handover', jsonb_build_object('required', r.handover_required, 'status', r.pickup_status,
            'verified_at', r.pickup_verified_at, 'verified_method', r.pickup_verified_method, 'confirmed_at', r.pickup_confirmed_at,
            'alert_kind', case when r.pickup_alert_at > now() - interval '2 hours' then r.pickup_alert_kind end,
            'alert_at', case when r.pickup_alert_at > now() - interval '2 hours' then r.pickup_alert_at end,
            'codes_active', r.pickup_codes_exp > now())) else '{}'::jsonb end
  from cm_districts pk
  join cm_districts dp on dp.id = r.dropoff_district_id
  left join couriers c on c.id = r.courier_id
  left join carriers k on k.id = r.carrier_id
  left join lateral (select * from public.net_courier_pos(c)) cp on true
  where pk.id = r.pickup_district_id
$function$;
