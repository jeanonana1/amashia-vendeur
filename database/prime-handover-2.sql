-- =====================================================================
-- Amachia Prime — Sécurité de la remise du colis, étape 2
-- Proximité (100 m au plus), refus des fausses positions, preuve de prise
-- en charge (position, distance, appareil, photo du colis) en append-only.
-- Migration ADDITIVE.
-- =====================================================================
alter table public.delivery_requests
  add column if not exists pickup_scan_lat double precision,
  add column if not exists pickup_scan_lng double precision,
  add column if not exists pickup_scan_accuracy integer,
  add column if not exists pickup_scan_distance_m integer,
  add column if not exists pickup_proof_photo text;

-- 5) Expéditeur : obtenir le QR et le code de secours ------------------------
-- Seul le compte qui a passé la commande (y compris un compte « sans inscription »,
-- dont la clé reste dans le navigateur qui a commandé) peut les obtenir.
-- Chaque appel crée de NOUVEAUX codes et invalide les précédents. Les codes ne sont
-- jamais stockés en clair : seule leur empreinte est gardée.
drop function if exists public.net_handover_codes(text);
create or replace function public.net_handover_codes(_code text, _lat double precision default null, _lng double precision default null, _accuracy integer default null)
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
  -- l'expéditeur est avec le colis : sa position du moment sert de point de référence (si elle est précise)
  if _lat between 1.5 and 13.5 and _lng between 8 and 16.5 and coalesce(_accuracy, 9999) <= 100 then
    update delivery_requests set pickup_lat = _lat, pickup_lng = _lng, pickup_loc_at = now(), pickup_accuracy = _accuracy where id = r.id;
  end if;
  tok := translate(encode(extensions.gen_random_bytes(18), 'base64'), '+/=', '-_');
  otp := lpad(((('x' || encode(extensions.gen_random_bytes(4), 'hex'))::bit(32)::bigint % 1000000))::text, 6, '0');
  salt := encode(extensions.gen_random_bytes(12), 'hex');
  update delivery_requests set pickup_token_hash = public.handover_hash(salt, tok), pickup_otp_hash = public.handover_hash(salt, otp),
    pickup_codes_salt = salt, pickup_codes_exp = exp, pickup_code_fails = 0, updated_at = now() where id = r.id;
  return jsonb_build_object('qr', 'AMP1|' || r.tracking_code || '|' || tok, 'otp', otp, 'expires_at', exp);
end $$;

grant execute on function public.net_handover_codes(text, double precision, double precision, integer) to authenticated;
revoke execute on function public.net_handover_codes(text, double precision, double precision, integer) from anon;

-- 6) Livreur : vérification au scan du QR ou à la saisie du code ---------------
-- _method = 'qr' (secret = contenu du QR) ou 'code' (secret = code à 6 chiffres, avec le code AP-…)
-- _info = { device_id, lat, lng, accuracy, mock }
create or replace function public.net_handover_verify(_method text, _secret text, _tracking text default null, _info jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers := public.net_courier_self(); r delivery_requests; trk text; sec text; ok boolean; dev text := left(nullif(_info->>'device_id', ''), 64);
  lat float8 := nullif(_info->>'lat', '')::float8; lng float8 := nullif(_info->>'lng', '')::float8; acc int := nullif(_info->>'accuracy', '')::numeric::int; dist int;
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

  -- code valide : il est détruit (usage unique, anti-rejeu), sauf si seule la localisation manque

  -- la personne qui scanne n'est PAS le livreur assigné
  if r.courier_id is distinct from c.id then
    update delivery_requests set pickup_token_hash = null, pickup_otp_hash = null, pickup_codes_exp = null, pickup_code_fails = 0, updated_at = now() where id = r.id;
    perform public.handover_log(r, c, 'scan_wrong_driver', _method, _info, jsonb_build_object('assigned_courier', r.courier_id));
    perform public.handover_alert(r, c.id, 'mauvais_livreur', jsonb_build_object('courier', c.full_name, 'courier_code', c.courier_code, 'method', _method));
    return jsonb_build_object('ok', false, 'reason', 'mauvais_livreur', 'message', 'Vous n''êtes pas le livreur assigné à cet envoi. L''expéditeur et Amachia Prime sont prévenus.');
  end if;

  -- bon livreur, mais pas depuis son téléphone autorisé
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
  perform public.handover_log(r, c, case when _method = 'qr' then 'scan_ok' else 'otp_ok' end, _method, _info, jsonb_build_object('distance_m', dist, 'reference', case when dist is null then 'aucune position de l''expéditeur' else 'position de l''expéditeur' end));
  perform public.net_req_event(r.id, 'accepte', 'Livreur vérifié sur place — en attente de la confirmation de l''expéditeur');
  return jsonb_build_object('ok', true, 'message', 'Vous êtes bien le livreur de cet envoi. L''expéditeur doit maintenant confirmer la remise du colis sur son téléphone. Prenez le colis en photo dès qu''il vous est remis.', 'photo_required', true, 'tracking_code', r.tracking_code);
end $$;


-- Photo du colis prise par le livreur au moment de la remise (preuve, non modifiable ensuite)
create or replace function public.net_handover_photo(_id uuid, _path text, _info jsonb default '{}'::jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers := public.net_courier_self(); r delivery_requests;
begin
  select * into r from delivery_requests where id = _id for update;
  if c.id is null or r.id is null or r.courier_id is distinct from c.id then raise exception 'Cette course ne vous est pas attribuée.'; end if;
  if not r.handover_required or r.pickup_status not in ('verifie', 'confirme') or r.status not in ('accepte', 'en_route') then raise exception 'La photo se prend au moment de la remise du colis.'; end if;
  if r.pickup_proof_photo is not null then raise exception 'La photo de prise en charge est déjà enregistrée.'; end if;
  if coalesce(_path, '') not like auth.uid()::text || '/%' then raise exception 'Photo invalide : renvoyez-la.'; end if;
  update delivery_requests set pickup_proof_photo = left(_path, 300), updated_at = now() where id = r.id;
  perform public.handover_log(r, c, 'pickup_photo', null, _info || jsonb_build_object('photo', _path), null);
  return jsonb_build_object('ok', true);
end $$;
grant execute on function public.net_handover_photo(uuid, text, jsonb) to authenticated;
revoke execute on function public.net_handover_photo(uuid, text, jsonb) from anon;

-- Pas de « Colis remis » sans la photo de prise en charge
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
    if r.handover_required and r.pickup_proof_photo is null then
      raise exception 'Prenez d''abord en photo le colis reçu (preuve de prise en charge).';
    end if;
    update delivery_requests set status = 'livre', delivered_at = now(), updated_at = now() where id = r.id;
    perform public.net_req_event(r.id, 'livre', 'Colis remis au destinataire');
  else
    raise exception 'Étape invalide : la course doit d''abord être récupérée, puis livrée.';
  end if;
  return jsonb_build_object('ok', true);
end $function$;

-- le livreur voit si la photo de prise en charge est faite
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
            'codes_active', r.pickup_codes_exp > now(), 'proof_photo', r.pickup_proof_photo is not null)) else '{}'::jsonb end
  from cm_districts pk
  join cm_districts dp on dp.id = r.dropoff_district_id
  left join couriers c on c.id = r.courier_id
  left join carriers k on k.id = r.carrier_id
  left join lateral (select * from public.net_courier_pos(c)) cp on true
  where pk.id = r.pickup_district_id
$function$;
