-- =====================================================================
-- Amachia Prime — Sécurité de la remise du colis, étape 3
-- Clé secrète créée dans le téléphone (Android Keystore). Le serveur garde la
-- clé publique ; chaque validation est signée sur un défi à usage unique, et la
-- signature est vérifiée par la fonction serveur « prime-handover-verify ».
-- Migration ADDITIVE.
-- =====================================================================
create table if not exists public.courier_device_keys (
  id bigint generated always as identity primary key,
  courier_id uuid not null,
  device_id text not null,
  public_key text not null,      -- clé publique (SPKI, base64) ; la clé privée ne quitte jamais le téléphone
  level text,                    -- strongbox / tee (puce sécurisée) / logiciel
  created_at timestamptz not null default now(),
  revoked_at timestamptz, revoked_reason text
);
create index if not exists courier_device_keys_active_idx on public.courier_device_keys (courier_id) where revoked_at is null;
alter table public.courier_device_keys enable row level security;
revoke all on public.courier_device_keys from anon, authenticated;
drop trigger if exists courier_device_keys_no_delete on public.courier_device_keys;
create trigger courier_device_keys_no_delete before delete on public.courier_device_keys
  for each row execute function public.handover_append_only();

create table if not exists public.handover_challenges (
  nonce text primary key,
  courier_id uuid not null,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  used_at timestamptz
);
alter table public.handover_challenges enable row level security;
revoke all on public.handover_challenges from anon, authenticated;

-- Téléphone réinitialisé (par l'entreprise, l'administration ou le livreur indépendant) : l'ancienne clé est révoquée
create or replace function public.courier_device_reset_revoke() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if old.bound_device_id is not null and new.bound_device_id is null then
    update courier_device_keys set revoked_at = now(), revoked_reason = 'téléphone réinitialisé' where courier_id = new.id and revoked_at is null;
  end if;
  return new;
end $$;
drop trigger if exists couriers_device_reset_revoke on public.couriers;
create trigger couriers_device_reset_revoke after update of bound_device_id on public.couriers
  for each row execute function public.courier_device_reset_revoke();

-- Enregistrement de la clé (une seule fois par téléphone relié)
create or replace function public.courier_register_key(_device_id text, _public_key text, _level text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers := public.current_courier(); k courier_device_keys; dev text := left(btrim(coalesce(_device_id, '')), 64);
begin
  if c.id is null then return jsonb_build_object('ok', false); end if;
  if coalesce(_public_key, '') !~ '^[A-Za-z0-9+/=]+$' or length(_public_key) not between 80 and 400 then raise exception 'Clé invalide.'; end if;
  if c.bound_device_id is null or c.bound_device_id <> dev then
    return jsonb_build_object('ok', false, 'reason', 'not_bound');
  end if;
  select * into k from courier_device_keys where courier_id = c.id and revoked_at is null order by created_at desc limit 1;
  if k.id is not null then
    if k.public_key = _public_key then return jsonb_build_object('ok', true, 'status', 'deja'); end if;
    if k.device_id <> dev then
      -- téléphone changé puis relié de nouveau : l'ancienne clé est remplacée
      update courier_device_keys set revoked_at = now(), revoked_reason = 'nouveau téléphone relié' where id = k.id;
    else
      -- même téléphone mais autre clé : application réinstallée ou copie. Refusé : réinitialisation nécessaire.
      perform public.net_log('device_key_mismatch', 'courier', c.id, left(dev, 64));
      return jsonb_build_object('ok', false, 'reason', 'key_mismatch');
    end if;
  end if;
  insert into courier_device_keys (courier_id, device_id, public_key, level) values (c.id, dev, _public_key, left(_level, 20));
  perform public.net_log('device_key_registered', 'courier', c.id, left(_level, 20));
  return jsonb_build_object('ok', true, 'status', 'enregistree');
end $$;

-- Défi à usage unique (2 minutes) à signer par la clé du téléphone
create or replace function public.net_handover_challenge()
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers := public.net_courier_self(); n text;
begin
  if c.id is null then raise exception 'Connectez-vous à votre compte livreur Amachia Prime.'; end if;
  perform public.net_throttle('handover_challenge', 30, interval '10 minutes');
  delete from handover_challenges where expires_at < now() - interval '1 day';
  n := translate(encode(extensions.gen_random_bytes(24), 'base64'), '+/=', '-_');
  insert into handover_challenges (nonce, courier_id, expires_at) values (n, c.id, now() + interval '2 minutes');
  return jsonb_build_object('nonce', n, 'has_key', exists (select 1 from courier_device_keys where courier_id = c.id and revoked_at is null));
end $$;

-- Cœur de la vérification (appelé par le livreur, ou par la fonction serveur qui a vérifié la signature)
-- _method = 'qr' (secret = contenu du QR) ou 'code' (secret = code à 6 chiffres, avec le code AP-…)
-- _info = { device_id, lat, lng, accuracy, mock }
create or replace function public.handover_verify_core(c couriers, _method text, _secret text, _tracking text, _info jsonb, _key_ok boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r delivery_requests; k courier_device_keys; trk text; sec text; ok boolean; dev text := left(nullif(_info->>'device_id', ''), 64);
  lat float8 := nullif(_info->>'lat', '')::float8; lng float8 := nullif(_info->>'lng', '')::float8; acc int := nullif(_info->>'accuracy', '')::numeric::int; dist int;
begin
  if c.id is null then raise exception 'Connectez-vous à votre compte livreur Amachia Prime.'; end if;
  -- limite d'essais par livreur (fonctionne aussi quand l'appel vient de la fonction serveur de signature)
  if (select count(*) from network_rate where uid = c.user_id and action = 'handover_verify' and at > now() - interval '10 minutes') >= 12 then
    raise exception 'Trop de tentatives : réessayez dans quelques minutes.' using errcode = 'P0001';
  end if;
  insert into network_rate (uid, action) values (c.user_id, 'handover_verify');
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

  -- code valide : il est détruit (usage unique, anti-rejeu), sauf si seule la localisation manque

  -- la personne qui scanne n'est PAS le livreur assigné
  if r.courier_id is distinct from c.id then
    update delivery_requests set pickup_token_hash = null, pickup_otp_hash = null, pickup_codes_exp = null, pickup_code_fails = 0, updated_at = now() where id = r.id;
    perform public.handover_log(r, c, 'scan_wrong_driver', _method, _info, jsonb_build_object('assigned_courier', r.courier_id));
    perform public.handover_alert(r, c.id, 'mauvais_livreur', jsonb_build_object('courier', c.full_name, 'courier_code', c.courier_code, 'method', _method));
    return jsonb_build_object('ok', false, 'reason', 'mauvais_livreur', 'message', 'Vous n''êtes pas le livreur assigné à cet envoi. L''expéditeur et Amachia Prime sont prévenus.');
  end if;

  -- bon livreur, mais pas depuis son téléphone autorisé
  -- clé du téléphone : si le livreur en a une, seule une demande SIGNÉE par cette clé est acceptée
  select * into k from courier_device_keys where courier_id = c.id and revoked_at is null order by created_at desc limit 1;
  if k.id is not null and not _key_ok then
    update delivery_requests set pickup_token_hash = null, pickup_otp_hash = null, pickup_codes_exp = null, pickup_code_fails = 0, updated_at = now() where id = r.id;
    perform public.handover_log(r, c, 'unsigned_attempt', _method, _info, null);
    perform public.handover_alert(r, c.id, 'mauvais_appareil', jsonb_build_object('courier', c.full_name, 'courier_code', c.courier_code, 'why', 'demande non signée par la clé du téléphone'));
    return jsonb_build_object('ok', false, 'reason', 'mauvais_appareil', 'message', 'Validation refusée : elle n''est possible que depuis l''application Prime de votre téléphone autorisé. Amachia Prime est prévenu.');
  end if;
  if dev is null or (c.bound_device_id is not null and c.bound_device_id <> dev) then
    update delivery_requests set pickup_token_hash = null, pickup_otp_hash = null, pickup_codes_exp = null, pickup_code_fails = 0, updated_at = now() where id = r.id;
    perform public.handover_log(r, c, 'wrong_device', _method, _info, jsonb_build_object('bound', c.bound_device_label));
    perform public.handover_alert(r, c.id, 'mauvais_appareil', jsonb_build_object('courier', c.full_name, 'courier_code', c.courier_code, 'device', dev));
    return jsonb_build_object('ok', false, 'reason', 'mauvais_appareil', 'message', 'Validation refusée : elle n''est possible que depuis votre téléphone autorisé. Amachia Prime est prévenu.');
  end if;

  -- fausse position (application de « faux GPS ») : refus et alerte
  if coalesce((_info->>'mock')::boolean, false) then
    update delivery_requests set pickup_token_hash = null, pickup_otp_hash = null, pickup_codes_exp = null, pickup_code_fails = 0, updated_at = now() where id = r.id;
    perform public.handover_log(r, c, 'mock_location', _method, _info, null);
    perform public.handover_alert(r, c.id, 'fausse_position', jsonb_build_object('courier', c.full_name, 'courier_code', c.courier_code));
    return jsonb_build_object('ok', false, 'reason', 'fausse_position', 'message', 'Position falsifiée détectée (application de faux GPS). Validation refusée, Amachia Prime est prévenu.');
  end if;
  -- position du livreur obligatoire et assez précise
  if lat is null or lng is null then
    perform public.handover_log(r, c, 'no_position', _method, _info, null);
    return jsonb_build_object('ok', false, 'reason', 'position', 'message', 'Activez la localisation du téléphone puis réessayez : la remise n''est validée que sur place.');
  end if;
  if coalesce(acc, 9999) > 100 then
    perform public.handover_log(r, c, 'position_imprecise', _method, _info, jsonb_build_object('accuracy', acc));
    return jsonb_build_object('ok', false, 'reason', 'position', 'message', 'Position GPS trop imprécise (' || coalesce(acc::text, '?') || ' m). Placez-vous à découvert quelques secondes puis réessayez.');
  end if;
  -- à 100 mètres au plus du point de prise en charge (position partagée par l'expéditeur)
  dist := round(public.net_km(lat, lng, r.pickup_lat, r.pickup_lng) * 1000);
  if dist is not null and dist > 100 then
    update delivery_requests set pickup_token_hash = null, pickup_otp_hash = null, pickup_codes_exp = null, pickup_code_fails = 0, updated_at = now() where id = r.id;
    perform public.handover_log(r, c, 'scan_out_of_zone', _method, _info, jsonb_build_object('distance_m', dist));
    perform public.handover_alert(r, c.id, 'scan_hors_zone', jsonb_build_object('courier', c.full_name, 'courier_code', c.courier_code, 'distance_m', dist));
    return jsonb_build_object('ok', false, 'reason', 'hors_zone', 'message', 'Vous êtes à ' || dist || ' m du point de prise en charge. La validation n''est possible qu''à 100 m au plus. Rapprochez-vous puis faites afficher un nouveau code par l''expéditeur.');
  end if;

  update delivery_requests set pickup_token_hash = null, pickup_otp_hash = null, pickup_codes_exp = null, pickup_code_fails = 0, updated_at = now() where id = r.id;
  update delivery_requests set pickup_scan_lat = lat, pickup_scan_lng = lng, pickup_scan_accuracy = acc, pickup_scan_distance_m = dist where id = r.id;
  update delivery_requests set pickup_status = 'verifie', pickup_verified_at = now(), pickup_verified_by = c.id, pickup_verified_method = _method, updated_at = now() where id = r.id;
  perform public.handover_log(r, c, case when _method = 'qr' then 'scan_ok' else 'otp_ok' end, _method, _info, jsonb_build_object('signed', _key_ok, 'key_level', k.level, 'distance_m', dist, 'reference', case when dist is null then 'aucune position de l''expéditeur' else 'position de l''expéditeur' end));
  perform public.net_req_event(r.id, 'accepte', 'Livreur vérifié sur place — en attente de la confirmation de l''expéditeur');
  return jsonb_build_object('ok', true, 'message', 'Vous êtes bien le livreur de cet envoi. L''expéditeur doit maintenant confirmer la remise du colis sur son téléphone. Prenez le colis en photo dès qu''il vous est remis.', 'photo_required', true, 'tracking_code', r.tracking_code);
end $$;



-- Appel direct par le livreur (ancienne application, sans clé) : la signature n'est pas prouvée
create or replace function public.net_handover_verify(_method text, _secret text, _tracking text default null, _info jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers := public.net_courier_self();
begin
  if c.id is null then raise exception 'Connectez-vous à votre compte livreur Amachia Prime.'; end if;
  return public.handover_verify_core(c, _method, _secret, _tracking, _info, false);
end $$;

-- Appel par la fonction serveur, APRÈS vérification de la signature : réservé au serveur (jamais au navigateur)
create or replace function public.net_handover_verify_signed(_uid uuid, _nonce text, _method text, _secret text, _tracking text, _info jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers; ch handover_challenges;
begin
  select * into c from couriers where user_id = _uid and status = 'active' limit 1;
  if c.id is null then raise exception 'Compte livreur introuvable.'; end if;
  update handover_challenges set used_at = now() where nonce = _nonce and courier_id = c.id and used_at is null and expires_at > now() returning * into ch;
  if ch.nonce is null then
    return jsonb_build_object('ok', false, 'reason', 'defi', 'message', 'Demande expirée : réessayez.');
  end if;
  return public.handover_verify_core(c, _method, _secret, _tracking, _info, true);
end $$;

revoke all on function public.handover_verify_core(couriers, text, text, text, jsonb, boolean) from public, anon, authenticated;
revoke all on function public.net_handover_verify_signed(uuid, text, text, text, text, jsonb) from public, anon, authenticated;
grant execute on function public.net_handover_verify_signed(uuid, text, text, text, text, jsonb) to service_role;
grant execute on function public.courier_register_key(text, text, text), public.net_handover_challenge() to authenticated;
revoke execute on function public.courier_register_key(text, text, text), public.net_handover_challenge() from anon;
