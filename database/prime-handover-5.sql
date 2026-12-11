-- =====================================================================
-- Amachia Prime — Sécurité de la remise du colis, étape 5
-- Livraison sécurisée : lien privé du destinataire (envoyé par l'expéditeur
-- sur WhatsApp), code de livraison à usage unique vérifié par le serveur,
-- « Ce n'est pas le bon livreur » côté destinataire, code secret (PIN) pour
-- les colis de valeur, saisi par le destinataire lui-même.
-- Migration ADDITIVE.
-- =====================================================================
alter table public.delivery_requests
  add column if not exists recipient_token text,
  add column if not exists delivery_status text not null default 'attente',
  add column if not exists delivery_token_hash text,
  add column if not exists delivery_otp_hash text,
  add column if not exists delivery_codes_salt text,
  add column if not exists delivery_codes_exp timestamptz,
  add column if not exists delivery_code_fails integer not null default 0,
  add column if not exists delivery_ref_lat double precision,
  add column if not exists delivery_ref_lng double precision,
  add column if not exists delivery_ref_accuracy integer,
  add column if not exists delivery_verified_at timestamptz,
  add column if not exists delivery_verified_method text,
  add column if not exists delivery_scan_lat double precision,
  add column if not exists delivery_scan_lng double precision,
  add column if not exists delivery_scan_accuracy integer,
  add column if not exists delivery_scan_distance_m integer,
  add column if not exists delivery_alert_at timestamptz,
  add column if not exists delivery_alert_kind text,
  add column if not exists high_value boolean not null default false,
  add column if not exists value_pin_hash text,
  add column if not exists value_pin_salt text,
  add column if not exists value_pin_fails integer not null default 0;
create unique index if not exists delivery_requests_recipient_token_idx on public.delivery_requests (recipient_token) where recipient_token is not null;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'delivery_requests_delivery_status_chk') then
    alter table public.delivery_requests add constraint delivery_requests_delivery_status_chk check (delivery_status in ('attente', 'livre', 'bloque'));
  end if;
end $$;

-- Alerte côté livraison (ne touche pas l'état de la prise en charge)
create or replace function public.delivery_alert(_r delivery_requests, _courier uuid, _kind text, _detail jsonb)
returns void language plpgsql security definer set search_path = public as $$
begin
  insert into security_alerts (request_id, courier_id, kind, detail) values (_r.id, _courier, _kind, _detail || jsonb_build_object('etape', 'livraison'));
  update delivery_requests set delivery_alert_at = now(), delivery_alert_kind = _kind, updated_at = now() where id = _r.id;
end $$;
revoke all on function public.delivery_alert(delivery_requests, uuid, text, jsonb) from public, anon, authenticated;

-- 1) Expéditeur : lien privé du destinataire (à envoyer sur WhatsApp) ---------------
create or replace function public.net_recipient_link(_code text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r delivery_requests;
begin
  select * into r from delivery_requests where tracking_code = upper(btrim(coalesce(_code, ''))) and sender_user_id = auth.uid() for update;
  if r.id is null then raise exception 'Envoi introuvable.'; end if;
  if not r.handover_required then raise exception 'Cet envoi n''utilise pas la livraison sécurisée.'; end if;
  if r.recipient_token is null then
    update delivery_requests set recipient_token = translate(encode(extensions.gen_random_bytes(18), 'base64'), '+/=', '-_') where id = r.id returning * into r;
  end if;
  return jsonb_build_object('token', r.recipient_token, 'recipient_name', r.recipient_name, 'recipient_phone', r.recipient_phone);
end $$;

-- 2) Expéditeur : code secret pour un colis de valeur (à transmettre lui-même au destinataire) ----
create or replace function public.net_set_value_pin(_code text, _pin text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r delivery_requests; salt text := encode(extensions.gen_random_bytes(12), 'hex'); p text := regexp_replace(coalesce(_pin, ''), '\D', '', 'g');
begin
  select * into r from delivery_requests where tracking_code = upper(btrim(coalesce(_code, ''))) and sender_user_id = auth.uid() for update;
  if r.id is null then raise exception 'Envoi introuvable.'; end if;
  if not r.handover_required then raise exception 'Cet envoi n''utilise pas la livraison sécurisée.'; end if;
  if r.status not in ('en_attente', 'accepte') then raise exception 'Le code secret se choisit avant que le livreur récupère le colis.'; end if;
  if p !~ '^\d{4,6}$' or p ~ '^(\d)\1+$' or p in ('1234', '12345', '123456', '4321', '654321') then raise exception 'Choisissez un code de 4 à 6 chiffres, difficile à deviner.'; end if;
  perform public.net_throttle('value_pin', 10, interval '1 hour');
  update delivery_requests set high_value = true, value_pin_salt = salt, value_pin_hash = public.handover_hash(salt, p), value_pin_fails = 0, updated_at = now() where id = r.id;
  insert into handover_events (request_id, actor_user, type, detail) values (r.id, auth.uid(), 'value_pin_set', null);
  return public.net_request_track(r.tracking_code);
end $$;

-- 3) Destinataire (sans compte) : suivi privé -------------------------------------------
create or replace function public.net_recipient_view(_token text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare r delivery_requests;
begin
  if coalesce(_token, '') !~ '^[A-Za-z0-9_-]{20,40}$' then return null; end if;
  select * into r from delivery_requests where recipient_token = _token;
  if r.id is null then return null; end if;
  return public.net_request_json(r, false) || jsonb_build_object('recipient_name', r.recipient_name, 'dropoff_address', r.dropoff_address,
    'delivery', jsonb_build_object('status', r.delivery_status, 'high_value', r.high_value, 'verified_at', r.delivery_verified_at,
      'codes_active', r.delivery_codes_exp > now(),
      'alert_kind', case when r.delivery_alert_at > now() - interval '2 hours' then r.delivery_alert_kind end));
end $$;

-- 4) Destinataire : QR + code de livraison (seulement quand le colis est en route) ---------
create or replace function public.net_recipient_codes(_token text, _lat double precision default null, _lng double precision default null, _accuracy integer default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r delivery_requests; tok text; otp text; salt text; exp timestamptz := now() + interval '30 minutes';
begin
  if coalesce(_token, '') !~ '^[A-Za-z0-9_-]{20,40}$' then raise exception 'Lien invalide.'; end if;
  select * into r from delivery_requests where recipient_token = _token for update;
  if r.id is null then raise exception 'Lien invalide.'; end if;
  if r.status <> 'en_route' then raise exception 'Le code de livraison s''affiche quand le livreur est en route avec votre colis.'; end if;
  if r.delivery_status = 'bloque' then raise exception 'Livraison bloquée : l''équipe Amachia Prime examine la situation.'; end if;
  if (select count(*) from handover_events where request_id = r.id and type = 'delivery_codes_issued' and created_at > now() - interval '1 hour') >= 20 then
    raise exception 'Trop de codes demandés : réessayez dans quelques minutes.';
  end if;
  tok := translate(encode(extensions.gen_random_bytes(18), 'base64'), '+/=', '-_');
  otp := lpad(((('x' || encode(extensions.gen_random_bytes(4), 'hex'))::bit(32)::bigint % 1000000))::text, 6, '0');
  salt := encode(extensions.gen_random_bytes(12), 'hex');
  update delivery_requests set delivery_token_hash = public.handover_hash(salt, tok), delivery_otp_hash = public.handover_hash(salt, otp),
    delivery_codes_salt = salt, delivery_codes_exp = exp, delivery_code_fails = 0, updated_at = now(),
    delivery_ref_lat = case when _lat between 1.5 and 13.5 and _lng between 8 and 16.5 and coalesce(_accuracy, 9999) <= 100 then _lat else delivery_ref_lat end,
    delivery_ref_lng = case when _lat between 1.5 and 13.5 and _lng between 8 and 16.5 and coalesce(_accuracy, 9999) <= 100 then _lng else delivery_ref_lng end,
    delivery_ref_accuracy = case when _lat between 1.5 and 13.5 and _lng between 8 and 16.5 and coalesce(_accuracy, 9999) <= 100 then _accuracy else delivery_ref_accuracy end
  where id = r.id;
  insert into handover_events (request_id, actor_user, type, lat, lng, accuracy) values (r.id, auth.uid(), 'delivery_codes_issued', _lat, _lng, _accuracy);
  return jsonb_build_object('qr', 'AMD1|' || r.tracking_code || '|' || tok, 'otp', otp, 'expires_at', exp);
end $$;

-- 5) Destinataire : « Ce n'est pas le bon livreur » -------------------------------------
create or replace function public.net_recipient_refuse(_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r delivery_requests; c couriers;
begin
  if coalesce(_token, '') !~ '^[A-Za-z0-9_-]{20,40}$' then raise exception 'Lien invalide.'; end if;
  select * into r from delivery_requests where recipient_token = _token for update;
  if r.id is null then raise exception 'Lien invalide.'; end if;
  if r.status <> 'en_route' then raise exception 'Ce colis n''est pas en cours de livraison.'; end if;
  if (select count(*) from handover_events where request_id = r.id and type = 'refused_by_recipient') >= 3 then raise exception 'Signalement déjà envoyé.'; end if;
  select * into c from couriers where id = r.courier_id;
  update delivery_requests set delivery_status = 'bloque', delivery_token_hash = null, delivery_otp_hash = null, delivery_codes_exp = null, updated_at = now() where id = r.id;
  perform public.handover_log(r, c, 'refused_by_recipient', null, '{}'::jsonb, null);
  perform public.delivery_alert(r, c.id, 'refus_utilisateur', jsonb_build_object('courier', c.full_name, 'courier_code', c.courier_code, 'par', 'destinataire'));
  perform public.net_req_event(r.id, 'en_route', 'Livraison bloquée par le destinataire : « ce n''est pas le bon livreur » — Amachia Prime examine');
  return public.net_recipient_view(_token);
end $$;

-- 6) Livreur : vérification du code de livraison (même logique que la prise en charge) ------
create or replace function public.delivery_verify_core(c couriers, _method text, _secret text, _tracking text, _info jsonb, _key_ok boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r delivery_requests; k courier_device_keys; trk text; sec text; ok boolean; dev text := left(nullif(_info->>'device_id', ''), 64);
  lat float8 := nullif(_info->>'lat', '')::float8; lng float8 := nullif(_info->>'lng', '')::float8; acc int := nullif(_info->>'accuracy', '')::numeric::int; dist int;
  pin text := regexp_replace(coalesce(_info->>'pin', ''), '\D', '', 'g');
  info jsonb := _info - 'pin';
begin
  if c.id is null then raise exception 'Connectez-vous à votre compte livreur Amachia Prime.'; end if;
  if (select count(*) from network_rate where uid = c.user_id and action = 'delivery_verify' and at > now() - interval '10 minutes') >= 12 then
    raise exception 'Trop de tentatives : réessayez dans quelques minutes.' using errcode = 'P0001';
  end if;
  insert into network_rate (uid, action) values (c.user_id, 'delivery_verify');
  if _method = 'qr' then
    if coalesce(_secret, '') !~ '^AMD1\|AP-[A-Z0-9]{6}\|[A-Za-z0-9_-]{20,40}$' then
      return jsonb_build_object('ok', false, 'reason', 'qr_inconnu', 'message', 'Ce QR code n''est pas un QR de livraison Amachia Prime.');
    end if;
    trk := split_part(_secret, '|', 2); sec := split_part(_secret, '|', 3);
  elsif _method = 'code' then
    trk := upper(btrim(coalesce(_tracking, ''))); sec := regexp_replace(coalesce(_secret, ''), '\D', '', 'g');
    if sec !~ '^\d{6}$' then return jsonb_build_object('ok', false, 'reason', 'code_format', 'message', 'Le code de livraison a 6 chiffres.'); end if;
  else
    raise exception 'Méthode inconnue.';
  end if;

  select * into r from delivery_requests where tracking_code = trk for update;
  if r.id is null or not r.handover_required then return jsonb_build_object('ok', false, 'reason', 'introuvable', 'message', 'Envoi introuvable.'); end if;
  if r.status <> 'en_route' or r.delivery_status <> 'attente' then
    return jsonb_build_object('ok', false, 'reason', 'hors_mission', 'message', case when r.delivery_status = 'bloque' then 'Livraison bloquée : l''équipe Amachia Prime examine la situation.' else 'Cette course n''est pas en cours de livraison.' end);
  end if;

  ok := r.delivery_codes_exp is not null and r.delivery_codes_exp > now()
    and public.handover_hash(r.delivery_codes_salt, sec) = case when _method = 'qr' then r.delivery_token_hash else r.delivery_otp_hash end;
  if not ok then
    perform public.handover_log(r, c, 'delivery_code_invalid', _method, info, jsonb_build_object('assigned', r.courier_id = c.id));
    update delivery_requests set delivery_code_fails = delivery_code_fails + 1, updated_at = now() where id = r.id returning * into r;
    if r.delivery_code_fails >= 5 then
      update delivery_requests set delivery_token_hash = null, delivery_otp_hash = null, delivery_codes_exp = null, delivery_code_fails = 0 where id = r.id;
      perform public.delivery_alert(r, c.id, 'trop_tentatives', jsonb_build_object('courier', c.full_name, 'courier_code', c.courier_code));
    end if;
    return jsonb_build_object('ok', false, 'reason', 'code_invalide', 'message', case when r.delivery_codes_exp is not null and r.delivery_codes_exp <= now() then 'Code expiré : demandez au destinataire d''afficher un nouveau code.' else 'Code incorrect ou déjà utilisé.' end);
  end if;

  if r.courier_id is distinct from c.id then
    update delivery_requests set delivery_token_hash = null, delivery_otp_hash = null, delivery_codes_exp = null, delivery_code_fails = 0 where id = r.id;
    perform public.handover_log(r, c, 'delivery_wrong_driver', _method, info, jsonb_build_object('assigned_courier', r.courier_id));
    perform public.delivery_alert(r, c.id, 'mauvais_livreur', jsonb_build_object('courier', c.full_name, 'courier_code', c.courier_code));
    return jsonb_build_object('ok', false, 'reason', 'mauvais_livreur', 'message', 'Vous n''êtes pas le livreur assigné à cet envoi. Amachia Prime est prévenu.');
  end if;

  select * into k from courier_device_keys where courier_id = c.id and revoked_at is null order by created_at desc limit 1;
  if (k.id is not null and not _key_ok) or dev is null or (c.bound_device_id is not null and c.bound_device_id <> dev) then
    update delivery_requests set delivery_token_hash = null, delivery_otp_hash = null, delivery_codes_exp = null, delivery_code_fails = 0 where id = r.id;
    perform public.handover_log(r, c, 'delivery_wrong_device', _method, info, null);
    perform public.delivery_alert(r, c.id, 'mauvais_appareil', jsonb_build_object('courier', c.full_name, 'courier_code', c.courier_code));
    return jsonb_build_object('ok', false, 'reason', 'mauvais_appareil', 'message', 'Validation refusée : elle n''est possible que depuis l''application Prime de votre téléphone autorisé. Amachia Prime est prévenu.');
  end if;

  if coalesce((info->>'mock')::boolean, false) then
    update delivery_requests set delivery_token_hash = null, delivery_otp_hash = null, delivery_codes_exp = null, delivery_code_fails = 0 where id = r.id;
    perform public.handover_log(r, c, 'mock_location', _method, info, jsonb_build_object('etape', 'livraison'));
    perform public.delivery_alert(r, c.id, 'fausse_position', jsonb_build_object('courier', c.full_name, 'courier_code', c.courier_code));
    return jsonb_build_object('ok', false, 'reason', 'fausse_position', 'message', 'Position falsifiée détectée (application de faux GPS). Validation refusée, Amachia Prime est prévenu.');
  end if;
  if lat is null or lng is null then
    return jsonb_build_object('ok', false, 'reason', 'position', 'message', 'Activez la localisation du téléphone puis réessayez : la livraison n''est validée que sur place.');
  end if;
  if coalesce(acc, 9999) > 100 then
    return jsonb_build_object('ok', false, 'reason', 'position', 'message', 'Position GPS trop imprécise (' || coalesce(acc::text, '?') || ' m). Placez-vous à découvert quelques secondes puis réessayez.');
  end if;
  dist := round(public.net_km(lat, lng, r.delivery_ref_lat, r.delivery_ref_lng) * 1000);
  if dist is not null and dist > 100 then
    update delivery_requests set delivery_token_hash = null, delivery_otp_hash = null, delivery_codes_exp = null, delivery_code_fails = 0 where id = r.id;
    perform public.handover_log(r, c, 'delivery_out_of_zone', _method, info, jsonb_build_object('distance_m', dist));
    perform public.delivery_alert(r, c.id, 'scan_hors_zone', jsonb_build_object('courier', c.full_name, 'courier_code', c.courier_code, 'distance_m', dist));
    return jsonb_build_object('ok', false, 'reason', 'hors_zone', 'message', 'Vous êtes à ' || dist || ' m du destinataire. La validation n''est possible qu''à 100 m au plus.');
  end if;

  -- colis de valeur : le destinataire saisit lui-même le code secret transmis par l'expéditeur
  if r.high_value then
    if pin = '' then
      return jsonb_build_object('ok', false, 'reason', 'pin_requis', 'message', 'Colis de valeur : le destinataire doit saisir lui-même le code secret que l''expéditeur lui a donné.');
    end if;
    if public.handover_hash(r.value_pin_salt, pin) <> r.value_pin_hash then
      update delivery_requests set value_pin_fails = value_pin_fails + 1, updated_at = now() where id = r.id returning * into r;
      perform public.handover_log(r, c, 'value_pin_invalid', _method, info, jsonb_build_object('essai', r.value_pin_fails));
      if r.value_pin_fails >= 5 then
        update delivery_requests set delivery_status = 'bloque', delivery_token_hash = null, delivery_otp_hash = null, delivery_codes_exp = null where id = r.id;
        perform public.delivery_alert(r, c.id, 'trop_tentatives', jsonb_build_object('courier', c.full_name, 'courier_code', c.courier_code, 'quoi', 'code secret du colis de valeur'));
        return jsonb_build_object('ok', false, 'reason', 'bloque', 'message', 'Trop de codes secrets incorrects : livraison bloquée, Amachia Prime est prévenu.');
      end if;
      return jsonb_build_object('ok', false, 'reason', 'pin_invalide', 'message', 'Code secret incorrect (' || r.value_pin_fails || '/5).');
    end if;
  end if;

  if r.pickup_proof_photo is null then
    return jsonb_build_object('ok', false, 'reason', 'photo', 'message', 'Prenez d''abord en photo le colis reçu chez l''expéditeur (preuve de prise en charge).');
  end if;

  update delivery_requests set delivery_token_hash = null, delivery_otp_hash = null, delivery_codes_exp = null, delivery_code_fails = 0,
    delivery_status = 'livre', delivery_verified_at = now(), delivery_verified_method = _method,
    delivery_scan_lat = lat, delivery_scan_lng = lng, delivery_scan_accuracy = acc, delivery_scan_distance_m = dist,
    status = 'livre', delivered_at = now(), updated_at = now() where id = r.id;
  perform public.handover_log(r, c, 'delivery_ok', _method, info, jsonb_build_object('signed', _key_ok, 'distance_m', dist, 'valeur', r.high_value,
    'reference', case when dist is null then 'aucune position du destinataire' else 'position du destinataire' end));
  perform public.net_req_event(r.id, 'livre', 'Colis remis au destinataire — code de livraison vérifié par le serveur');
  return jsonb_build_object('ok', true, 'message', 'Livraison confirmée : le code du destinataire est vérifié. Bravo !');
end $$;
revoke all on function public.delivery_verify_core(couriers, text, text, text, jsonb, boolean) from public, anon, authenticated;

create or replace function public.net_delivery_verify(_method text, _secret text, _tracking text default null, _info jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers := public.net_courier_self();
begin
  if c.id is null then raise exception 'Connectez-vous à votre compte livreur Amachia Prime.'; end if;
  return public.delivery_verify_core(c, _method, _secret, _tracking, _info, false);
end $$;

create or replace function public.net_delivery_verify_signed(_uid uuid, _nonce text, _method text, _secret text, _tracking text, _info jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers; ch handover_challenges;
begin
  select * into c from couriers where user_id = _uid and status = 'active' limit 1;
  if c.id is null then raise exception 'Compte livreur introuvable.'; end if;
  update handover_challenges set used_at = now() where nonce = _nonce and courier_id = c.id and used_at is null and expires_at > now() returning * into ch;
  if ch.nonce is null then return jsonb_build_object('ok', false, 'reason', 'defi', 'message', 'Demande expirée : réessayez.'); end if;
  return public.delivery_verify_core(c, _method, _secret, _tracking, _info, true);
end $$;

revoke all on function public.net_delivery_verify_signed(uuid, text, text, text, text, jsonb) from public, anon, authenticated;
grant execute on function public.net_delivery_verify_signed(uuid, text, text, text, text, jsonb) to service_role;
grant execute on function public.net_delivery_verify(text, text, text, jsonb), public.net_recipient_link(text), public.net_set_value_pin(text, text) to authenticated;
revoke execute on function public.net_delivery_verify(text, text, text, jsonb), public.net_recipient_link(text), public.net_set_value_pin(text, text) from anon;
grant execute on function public.net_recipient_view(text), public.net_recipient_codes(text, double precision, double precision, integer), public.net_recipient_refuse(text) to anon, authenticated;

-- 7) Plus de « Colis remis » déclaré par le livreur seul pour les envois sécurisés ----------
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
    if r.handover_required then
      raise exception 'Scannez le QR code du destinataire (ou saisissez son code de livraison) : la livraison est validée par le serveur.';
    end if;
    update delivery_requests set status = 'livre', delivered_at = now(), updated_at = now() where id = r.id;
    perform public.net_req_event(r.id, 'livre', 'Colis remis au destinataire');
  else
    raise exception 'Étape invalide : la course doit d''abord être récupérée, puis livrée.';
  end if;
  return jsonb_build_object('ok', true);
end $function$;

-- 8) État de la livraison sécurisée pour l'expéditeur et le livreur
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
$function$;
