-- =====================================================================
-- Amachia Prime — Sécurité, étape A
-- • Téléphone : connexion possible sur un nouveau téléphone, mais AUCUNE commande tant qu'il
--   n'est pas enregistré (IMEI saisi + capture *#06#). Indépendant : il l'enregistre lui-même ;
--   livreur d'entreprise : seule l'entreprise change l'IMEI. Historique non modifiable.
-- • Acceptation des courses uniquement dans l'application, sur le téléphone enregistré.
-- • Délai de 2 jours pour les NOUVEAUX livreurs (indépendants ou ajoutés par une entreprise).
-- • Marketplace amachia.com : passage obligatoire par le centre d'appels avant les livreurs.
-- • Suivi : pause horaire retirée (suivi lié au statut « en service »).
-- Migration additive (sauf suppression des 43 positions de test, demandée par le propriétaire).
-- =====================================================================

-- 1) Délai de 2 jours : seulement pour les comptes créés à partir de maintenant
alter table public.couriers add column if not exists active_from timestamptz;
create or replace function public.couriers_set_active_from() returns trigger language plpgsql as $$
begin
  if new.active_from is null then new.active_from := now() + interval '2 days'; end if;
  return new;
end $$;
drop trigger if exists couriers_active_from on public.couriers;
create trigger couriers_active_from before insert on public.couriers for each row execute function public.couriers_set_active_from();

create or replace function public.courier_ready(c couriers) returns boolean language sql stable set search_path = public as $$
  select c.id is not null and c.status = 'active' and coalesce(c.active_from, '-infinity'::timestamptz) <= now()
$$;

-- 2) Téléphone de la session : enregistré ou non
create table if not exists public.courier_session_devices (
  session_id text primary key,
  courier_id uuid not null,
  device_id text not null,
  registered boolean not null default false,
  updated_at timestamptz not null default now()
);
alter table public.courier_session_devices enable row level security;
revoke all on public.courier_session_devices from anon, authenticated;

create or replace function public.courier_device_ok(c couriers) returns boolean language sql stable security definer set search_path = public as $$
  select c.id is not null and c.bound_device_id is not null and exists (
    select 1 from courier_session_devices s
    where s.session_id = coalesce(auth.jwt() ->> 'session_id', '') and s.courier_id = c.id and s.device_id = c.bound_device_id and s.registered)
$$;

-- 3) Historique des changements de téléphone (non modifiable)
create table if not exists public.device_change_history (
  id bigint generated always as identity primary key,
  courier_id uuid not null,
  old_device_id text, old_label text, new_device_id text, new_label text,
  old_imei text, new_imei text, capture_path text,
  actor text not null,            -- livreur / entreprise / admin
  changed_by uuid,
  at timestamptz not null default now()
);
create index if not exists device_change_history_courier_idx on public.device_change_history (courier_id, at desc);
alter table public.device_change_history enable row level security;
revoke all on public.device_change_history from anon, authenticated;
drop trigger if exists device_change_history_no_change on public.device_change_history;
create trigger device_change_history_no_change before update or delete on public.device_change_history
  for each row execute function public.handover_append_only();

-- clé du téléphone révoquée dès que le téléphone relié change (ou est détaché)
create or replace function public.courier_device_reset_revoke() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if old.bound_device_id is not null and new.bound_device_id is distinct from old.bound_device_id then
    update courier_device_keys set revoked_at = now(), revoked_reason = case when new.bound_device_id is null then 'téléphone détaché' else 'nouveau téléphone enregistré' end
    where courier_id = new.id and revoked_at is null;
  end if;
  return new;
end $$;

-- 4) Ouverture de l'application : le téléphone est enregistré ou non (plus de blocage de connexion)
create or replace function public.courier_register_phone(_info jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers := current_courier(); dev text := left(btrim(coalesce(_info->>'device_id', '')), 64); ph courier_phones;
  lbl text := nullif(btrim(concat_ws(' ', nullif(_info->>'manufacturer', ''), nullif(_info->>'model', ''))), '');
  sid text := coalesce(auth.jwt() ->> 'session_id', ''); reg boolean := false; reason text; brand_ok boolean;
begin
  if c.id is null or dev = '' then return jsonb_build_object('ok', false); end if;
  brand_ok := c.imei is null or public.imei_brand_ok(c.imei, _info->>'manufacturer') is not false;
  if c.bound_device_id is null then
    if brand_ok then
      update couriers set bound_device_id = dev, bound_device_label = left(lbl, 80), bound_at = now() where id = c.id returning * into c;
      reg := true;
    else reason := 'imei_mismatch'; end if;
  elsif c.bound_device_id = dev then
    if brand_ok then reg := true; else reason := 'imei_mismatch'; end if;
  else
    reason := 'other_device';
  end if;
  insert into courier_phones (courier_id, device_id, manufacturer, model, android, app_build, is_first, imei)
  values (c.id, dev, left(_info->>'manufacturer', 60), left(_info->>'model', 80), left(_info->>'android', 40), nullif(_info->>'build', '')::int,
    not exists (select 1 from courier_phones p where p.courier_id = c.id), case when reg then c.imei end)
  on conflict (courier_id, device_id) do update set manufacturer = excluded.manufacturer, model = excluded.model, android = excluded.android,
    app_build = excluded.app_build, last_seen_at = now(), imei = coalesce(courier_phones.imei, excluded.imei)
  returning * into ph;
  if sid <> '' then
    insert into courier_session_devices (session_id, courier_id, device_id, registered) values (sid, c.id, dev, reg)
    on conflict (session_id) do update set courier_id = excluded.courier_id, device_id = excluded.device_id, registered = excluded.registered, updated_at = now();
  end if;
  -- connexion sur un autre téléphone : signalée à l'administration (une fois par jour et par téléphone)
  if reason = 'other_device' and not exists (select 1 from security_alerts a where a.courier_id = c.id and a.kind = 'nouveau_telephone'
       and a.detail->>'device' = dev and a.created_at > now() - interval '1 day') then
    insert into security_alerts (courier_id, kind, detail) values (c.id, 'nouveau_telephone',
      jsonb_build_object('courier', c.full_name, 'courier_code', c.courier_code, 'device', dev, 'model', lbl, 'bound', c.bound_device_label));
  end if;
  return jsonb_build_object('ok', true, 'registered', reg, 'reason', reason,
    'company', c.carrier_id is not null, 'company_name', (select name from carriers where id = c.carrier_id),
    'bound_label', c.bound_device_label, 'model', lbl,
    'imei_brand', case when reason = 'imei_mismatch' then (select brand from imei_tac where tac = left(c.imei, 8)) end,
    -- chaque compte doit avoir l'IMEI ET la capture *#06#
    'imei_required', reg and (c.imei is null or coalesce(c.network_docs->>'imei_capture', '') = ''),
    'active_from', c.active_from);
end $$;

-- 5) Livreur indépendant : enregistrer ce téléphone (IMEI saisi + capture d'écran)
create or replace function public.courier_register_device(_device_id text, _imei text, _capture_path text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers := current_courier(); dev text := left(btrim(coalesce(_device_id, '')), 64); d text := regexp_replace(coalesce(_imei, ''), '\D', '', 'g');
  ph courier_phones; old couriers; sid text := coalesce(auth.jwt() ->> 'session_id', '');
begin
  if c.id is null then raise exception 'Compte livreur non activé.'; end if;
  if c.carrier_id is not null then raise exception 'Seule votre entreprise peut enregistrer un nouveau téléphone pour votre compte : demandez-lui de saisir l''IMEI de ce téléphone et d''ajouter la capture d''écran.'; end if;
  select * into ph from courier_phones where courier_id = c.id and device_id = dev;
  if ph.courier_id is null then raise exception 'Téléphone inconnu : fermez puis rouvrez l''application.'; end if;
  if not public.imei_valid(d) then raise exception 'IMEI invalide : il doit comporter 15 chiffres (composez *#06# pour l''afficher).'; end if;
  if exists (select 1 from couriers where imei = d and id <> c.id) then raise exception 'Cet IMEI est déjà relié à un autre livreur.'; end if;
  if public.imei_brand_ok(d, ph.manufacturer) is false then
    raise exception 'Cet IMEI appartient à un téléphone % : il ne correspond pas à ce téléphone. Tapez *#06# sur ce téléphone et recopiez le numéro affiché.', (select brand from imei_tac where tac = left(d, 8));
  end if;
  if coalesce(_capture_path, '') !~ ('^net/' || auth.uid()::text || '/') then raise exception 'Ajoutez la capture d''écran de l''IMEI (*#06#).'; end if;
  perform public.net_throttle('register_device', 5, interval '7 days');
  old := c;
  update couriers set imei = d, bound_device_id = dev, bound_device_label = left(nullif(btrim(concat_ws(' ', ph.manufacturer, ph.model)), ''), 80), bound_at = now(),
    network_docs = coalesce(network_docs, '{}'::jsonb) || jsonb_build_object('imei_capture', _capture_path)
  where id = c.id returning * into c;
  update courier_phones set imei = d where courier_id = c.id and device_id = dev;
  if sid <> '' then update courier_session_devices set registered = true, updated_at = now() where session_id = sid and courier_id = c.id; end if;
  if old.bound_device_id is distinct from dev or old.imei is distinct from d then
    insert into device_change_history (courier_id, old_device_id, old_label, new_device_id, new_label, old_imei, new_imei, capture_path, actor, changed_by)
    values (c.id, old.bound_device_id, old.bound_device_label, dev, c.bound_device_label, old.imei, d, _capture_path, 'livreur', auth.uid());
  end if;
  perform public.net_log('courier_register_device', 'courier', c.id, c.bound_device_label);
  return jsonb_build_object('ok', true, 'registered', true, 'label', c.bound_device_label);
end $$;

-- 6) Livreur indépendant depuis son espace : IMEI + capture (détacher reste possible)
drop function if exists public.net_set_my_device(text, boolean);
create or replace function public.net_set_my_device(_imei text, _unbind boolean default false, _capture text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers; d text := regexp_replace(coalesce(_imei, ''), '\D', '', 'g');
begin
  select * into c from couriers where user_id = auth.uid() and network_kind = 'independant' limit 1;
  if c.id is null then raise exception 'Réservé aux livreurs indépendants : l''IMEI d''un livreur d''entreprise est géré par son entreprise.'; end if;
  perform public.net_throttle('device_change', 10, interval '1 day');
  if d <> '' and not public.imei_valid(d) then raise exception 'IMEI invalide : 15 chiffres (composez *#06# pour l''afficher).'; end if;
  if d <> '' and exists (select 1 from couriers where imei = d and id <> c.id) then raise exception 'Cet IMEI est déjà relié à un autre livreur.'; end if;
  if d <> '' and d is distinct from c.imei and coalesce(_capture, '') !~ ('^net/' || auth.uid()::text || '/') then
    raise exception 'Ajoutez la capture d''écran de l''IMEI (*#06#) du nouveau téléphone.';
  end if;
  update couriers set imei = coalesce(nullif(d, ''), imei),
    network_docs = case when coalesce(_capture, '') <> '' then coalesce(network_docs, '{}'::jsonb) || jsonb_build_object('imei_capture', _capture) else network_docs end,
    bound_device_id = case when _unbind or (d <> '' and d is distinct from c.imei) then null else bound_device_id end,
    bound_device_label = case when _unbind or (d <> '' and d is distinct from c.imei) then null else bound_device_label end,
    bound_at = case when _unbind or (d <> '' and d is distinct from c.imei) then null else bound_at end
  where id = c.id;
  if _unbind or (d <> '' and d is distinct from c.imei) then
    insert into device_change_history (courier_id, old_device_id, old_label, new_device_id, new_label, old_imei, new_imei, capture_path, actor, changed_by)
    values (c.id, c.bound_device_id, c.bound_device_label, null, null, c.imei, coalesce(nullif(d, ''), c.imei), nullif(_capture, ''), 'livreur', auth.uid());
  end if;
  perform public.net_log('device_change', 'courier', c.id);
  return public.net_my_device();
end $$;
grant execute on function public.net_set_my_device(text, boolean, text), public.courier_register_device(text, text, text) to authenticated;
revoke execute on function public.net_set_my_device(text, boolean, text), public.courier_register_device(text, text, text) from anon;

-- 7) Entreprise : détacher le téléphone d'un livreur → historique
create or replace function public.net_company_reset_device(_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare k carriers := public.net_my_carrier(); c couriers;
begin
  if k.id is null then raise exception 'Réservé aux entreprises.'; end if;
  select * into c from couriers where id = _id and carrier_id = k.id;
  if c.id is null then raise exception 'Livreur introuvable dans votre équipe.'; end if;
  update couriers set bound_device_id = null, bound_device_label = null, bound_at = null where id = c.id;
  insert into device_change_history (courier_id, old_device_id, old_label, old_imei, new_imei, actor, changed_by)
  values (c.id, c.bound_device_id, c.bound_device_label, c.imei, c.imei, 'entreprise', auth.uid());
  perform public.net_log('company_reset_device', 'courier', _id);
end $$;

-- 8) Jetons d'alerte : seulement pour le téléphone enregistré
create or replace function public.courier_push_register(_token text)
returns void language plpgsql security definer set search_path = public as $$
declare c couriers := current_courier();
begin
  if c.id is null then raise exception 'Compte livreur non activé.'; end if;
  if length(coalesce(_token, '')) < 20 then return; end if;
  if not public.courier_device_ok(c) then delete from courier_push_tokens where token = _token; return; end if;
  insert into courier_push_tokens (token, courier_id) values (_token, c.id)
  on conflict (token) do update set courier_id = excluded.courier_id, updated_at = now();
  delete from courier_push_tokens where courier_id = c.id and token not in (select token from courier_push_tokens where courier_id = c.id order by updated_at desc limit 3);
end $$;

-- 9) Marketplace amachia.com : toujours confirmée par le centre d'appels avant d'aller aux livreurs
create or replace function public.trg_cc_needs_confirm() returns trigger language plpgsql security definer set search_path = public as $$
begin
  new.cc_needs_confirm := true;
  return new;
end $$;
update public.callcenter_settings set confirm_required = true where id = 1;

-- 10) Suivi : plus de pause horaire (le suivi dépend uniquement du statut « en service »)
update public.tracking_settings set pause_end = pause_start where id = 1;

-- 11) Positions de test hors mission (43) : supprimées à la demande du propriétaire
delete from public.driver_locations where delivery_id is null and order_id is null;

CREATE OR REPLACE FUNCTION public.net_requests_inbox()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare c couriers := public.net_courier_self(); k carriers := public.net_my_carrier(); dev_ok boolean;
begin
  if c.id is null and k.id is null then raise exception 'Compte introuvable.'; end if;
  perform public.net_requests_tick();
  -- livreur connecté depuis un téléphone non enregistré (ou depuis le site) : aucune course
  dev_ok := c.id is not null and public.courier_device_ok(c);
  if c.id is not null and not dev_ok and k.id is null then return '[]'::jsonb; end if;
  if not coalesce(dev_ok, false) then c := null; end if;
  return coalesce((select jsonb_agg(public.net_request_json(r, true) || jsonb_build_object('id', r.id, 'respond_before', r.respond_before,
      'courier_id', r.courier_id, 'courier_name', (select full_name from couriers where id = r.courier_id), 'mine', c.id is not null and r.courier_id = c.id,
      'sender_phone', case when r.status in ('accepte', 'en_route') and c.id is not null and r.courier_id = c.id then r.sender_phone end,
      'recipient_phone', case when r.status in ('accepte', 'en_route') and c.id is not null and r.courier_id = c.id then r.recipient_phone end)
      order by (r.status = 'en_attente') desc, coalesce(r.scheduled_at, r.created_at))
    from delivery_requests r
    where ((c.id is not null and r.courier_id = c.id) or (k.id is not null and r.carrier_id = k.id))
      and (r.status in ('en_attente', 'accepte', 'en_route') or r.updated_at > now() - interval '3 days')), '[]'::jsonb);
end $function$

;
CREATE OR REPLACE FUNCTION public.net_request_respond(_id uuid, _accept boolean, _courier uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare c couriers := public.net_courier_self(); r delivery_requests;
begin
  select * into r from delivery_requests where id = _id for update;
  if c.id is null then raise exception 'Seul le livreur sollicité peut accepter ou décliner une course, depuis l''application Prime.'; end if;
  if r.id is null or r.courier_id is distinct from c.id then raise exception 'Cette demande ne vous est pas destinée.'; end if;
  if not public.courier_device_ok(c) then raise exception 'Les courses s''acceptent uniquement dans l''application Prime, sur votre téléphone enregistré.'; end if;
  if r.status <> 'en_attente' then raise exception 'Cette demande n''est plus en attente.'; end if;
  if not _accept then
    perform public.net_req_event(r.id, 'en_attente', 'Le livreur a décliné : recherche du suivant');
    update delivery_requests set respond_before = null where id = r.id;
    perform public.net_request_assign(r.id);
    return jsonb_build_object('ok', true);
  end if;
  if c.status <> 'active' or (c.network_kind = 'independant' and c.network_status <> 'actif') or c.company_disabled then raise exception 'Votre compte n''est pas actif.'; end if;
  update delivery_requests set status = 'accepte', accepted_at = now(), respond_before = null, updated_at = now() where id = r.id;
  perform public.net_req_event(r.id, 'accepte', 'Course acceptée par ' || split_part(c.full_name, ' ', 1));
  return jsonb_build_object('ok', true, 'courier', c.full_name);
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
    return jsonb_build_object('kind', 'independant', 'status', c.network_status, 'review_note', c.review_note, 'active_from', c.active_from,
      'profile', jsonb_build_object('id', c.id, 'full_name', c.full_name, 'phone', c.phone, 'email', c.email, 'photo_url', c.photo_url, 'city', c.city,
        'transport', c.vehicle_type, 'vehicle_plate', c.vehicle_plate, 'momo_number', c.momo_number, 'momo_network', c.momo_network, 'momo_name', c.momo_name, 'birth_date', c.birth_date, 'first_name', c.first_name, 'last_name', c.last_name,
        'available', c.availability <> 'offline', 'courier_code', c.courier_code, 'has_id', c.id_front_path is not null, 'created_at', c.created_at),
      'stats', public.net_stats(c.id, null, since),
      'upgrade', case when k.id is not null then jsonb_build_object('company_name', k.name, 'status', k.network_status, 'review_note', k.review_note, 'created_at', k.created_at) end);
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
CREATE OR REPLACE FUNCTION public.net_request_offers_raw(_pickup bigint, _dropoff bigint, _size text, _exclude uuid[] DEFAULT '{}'::uuid[], _lat double precision DEFAULT NULL::double precision, _lng double precision DEFAULT NULL::double precision)
 RETURNS TABLE(tariff_id uuid, courier_id uuid, carrier_id uuid, price integer, covers_pickup boolean, name text, kind text, transport text, logo text, done bigint, distance_km double precision, eta_min integer)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select t.id, t.courier_id, t.carrier_id, public.net_effective_price(t.price, d.tariff_cap),
    exists (select 1 from delivery_tariffs p where p.district_id = _pickup and public.net_tariff_live(p)
            and ((t.courier_id is not null and p.courier_id = t.courier_id) or (t.carrier_id is not null and p.carrier_id = t.carrier_id))),
    coalesce(k.name, split_part(c.full_name, ' ', 1) || coalesce(' ' || left(nullif(split_part(c.full_name, ' ', 2), ''), 1) || '.', '')),
    case when t.courier_id is not null then 'independant' else 'entreprise' end,
    coalesce(c.vehicle_type, near.vehicle_type), coalesce(k.logo_url, c.photo_url),
    (select count(*) from deliveries x where x.status = 'delivered' and ((t.courier_id is not null and x.courier_id = t.courier_id) or (t.carrier_id is not null and x.carrier_id = t.carrier_id)))
      + (select count(*) from delivery_requests y where y.status = 'livre' and ((t.courier_id is not null and y.courier_id = t.courier_id) or (t.carrier_id is not null and y.carrier_id = t.carrier_id))),
    round(coalesce(public.net_km(_lat, _lng, cpos.lat, cpos.lng), near.km)::numeric, 1)::double precision,
    public.net_eta_min(coalesce(public.net_km(_lat, _lng, cpos.lat, cpos.lng), near.km), coalesce(c.vehicle_type, near.vehicle_type))
  from delivery_tariffs t
  join cm_districts d on d.id = t.district_id
  left join couriers c on c.id = t.courier_id
  left join carriers k on k.id = t.carrier_id
  left join lateral (select * from public.net_courier_pos(c)) cpos on t.courier_id is not null
  left join lateral (
    select public.net_km(_lat, _lng, p.lat, p.lng) km, cc.vehicle_type
    from couriers cc cross join lateral public.net_courier_pos(cc) p
    where t.carrier_id is not null and cc.carrier_id = t.carrier_id and public.courier_ready(cc) and not cc.company_disabled and cc.availability <> 'offline'
      and not (_size = 'volumineux' and cc.vehicle_type in ('velo', 'pied'))
    order by public.net_km(_lat, _lng, p.lat, p.lng) nulls last limit 1
  ) near on true
  where t.district_id = _dropoff and public.net_tariff_live(t)
    and not (coalesce(t.courier_id, t.carrier_id) = any(coalesce(_exclude, '{}')))
    and not (_size = 'volumineux' and t.courier_id is not null and c.vehicle_type in ('velo', 'pied'))
    and (t.courier_id is null or public.courier_ready(c))
$function$

;
CREATE OR REPLACE FUNCTION public.net_request_assign(_req uuid, _tariff uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare r delivery_requests; o record; cc couriers; tries int := 0;
begin
  select * into r from delivery_requests where id = _req for update;
  if r.id is null or r.status <> 'en_attente' then return; end if;
  loop
    tries := tries + 1;
    exit when tries > 20;
    select * into o from public.net_request_offers_raw(r.pickup_district_id, r.dropoff_district_id, r.parcel_size, r.tried, r.pickup_lat, r.pickup_lng) x
      where (_tariff is null or tries > 1 or x.tariff_id = _tariff)
      order by x.distance_km nulls last, x.price, x.covers_pickup desc, x.done desc limit 1;
    if o.tariff_id is null then
      update delivery_requests set tariff_id = null, courier_id = null, carrier_id = null, respond_before = null, updated_at = now() where id = r.id;
      perform public.net_req_event(r.id, 'en_attente', 'Recherche d''un livreur par l''équipe Amachia Prime');
      return;
    end if;
    if o.carrier_id is null then
      update delivery_requests set tariff_id = o.tariff_id, courier_id = o.courier_id, carrier_id = null,
        respond_before = now() + interval '10 minutes', tried = tried || o.courier_id, updated_at = now() where id = r.id;
      perform public.net_req_event(r.id, 'en_attente', 'Demande envoyée à ' || o.name || coalesce(' (à ' || o.distance_km::text || ' km)', ''));
      return;
    end if;
    -- offre d'une entreprise : directement à son livreur actif le plus proche du colis (pas encore sollicité pour cet envoi)
    select c.* into cc from couriers c left join lateral public.net_courier_pos(c) p on true
    where c.carrier_id = o.carrier_id and public.courier_ready(c) and not c.company_disabled and c.user_id is not null
      and c.availability <> 'offline' and not (c.id = any(r.tried))
      and not (r.parcel_size = 'volumineux' and c.vehicle_type in ('velo', 'pied'))
    order by public.net_km(r.pickup_lat, r.pickup_lng, p.lat, p.lng) nulls last, c.last_seen_at desc nulls last limit 1;
    if cc.id is not null then
      update delivery_requests set tariff_id = o.tariff_id, courier_id = cc.id, carrier_id = o.carrier_id,
        respond_before = now() + interval '10 minutes', tried = tried || cc.id, updated_at = now() where id = r.id;
      perform public.net_req_event(r.id, 'en_attente', 'Demande envoyée à ' || split_part(cc.full_name, ' ', 1) || ' (' || o.name || ')');
      return;
    end if;
    -- aucun livreur disponible dans cette entreprise : on passe à l'offre suivante
    update delivery_requests set tried = tried || o.carrier_id where id = r.id returning * into r;
  end loop;
end $function$

;
CREATE OR REPLACE FUNCTION public.dispatch_eligible(o orders, c couriers)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare age double precision; d double precision; fresh boolean; chosen uuid; cands uuid[]; npts int;
begin
  -- commande pas encore confirmée par le Calling Center : invisible pour les livreurs
  if o.cc_needs_confirm and o.cc_confirmed_at is null then return null; end if;
  if c.id is null or c.status <> 'active' or c.availability = 'offline' then return null; end if;
  -- nouveau livreur : aucune commande pendant ses 2 premiers jours
  if not public.courier_ready(c) then return null; end if;
  if c.city is not null and lower(order_courier_city(o)) <> lower(c.city) then return null; end if;
  if exists (select 1 from courier_declines x where x.order_id = o.id and x.courier_id = c.id) then return null; end if;
  age := extract(epoch from now() - coalesce((select min(f.created_at) from courier_feed f where f.order_id = o.id and f.kind = 'new_order'), o.created_at));
  fresh := c.last_loc_at is not null and c.last_loc_at > now() - interval '10 minutes';
  -- points de retrait : chaque boutique de la commande qui a une position
  select count(*), min(case when fresh then geo_km(c.last_lat, c.last_lng, p.lat, p.lng) end) into npts, d
  from (select distinct s.pickup_lat lat, s.pickup_lng lng from order_items i join sellers s on s.id = i.seller_id
        where i.order_id = o.id and i.seller_status <> 'cancelled' and s.pickup_lat is not null and s.pickup_lng is not null) p;
  if npts = 0 or age > 120 then return jsonb_build_object('km', d, 'wave', 3); end if;   -- aucune boutique localisée ou vague 3 : toute la ville
  if d is null or d > 6 then return null; end if;                                         -- hors zone (ou position inconnue) pendant les vagues 1 et 2
  if age > 45 then return jsonb_build_object('km', d, 'wave', 2); end if;
  -- vague 1 : pour chaque boutique, le livreur disponible le plus proche ; si ce ne sont pas les mêmes, tirage au sort
  select array_agg(distinct n.cid order by n.cid) into cands from (
    select (select x.id from couriers x
            where x.status = 'active' and x.availability = 'available' and x.last_loc_at > now() - interval '10 minutes'
              and (x.city is null or lower(x.city) = lower(order_courier_city(o)))
              and not exists (select 1 from courier_declines y where y.order_id = o.id and y.courier_id = x.id)
              and not exists (select 1 from deliveries z where z.courier_id = x.id and z.status in ('assigned', 'picked_up', 'in_transit'))
            order by geo_km(x.last_lat, x.last_lng, p.lat, p.lng) limit 1) cid
    from (select distinct s.pickup_lat lat, s.pickup_lng lng from order_items i join sellers s on s.id = i.seller_id
          where i.order_id = o.id and i.seller_status <> 'cancelled' and s.pickup_lat is not null and s.pickup_lng is not null) p) n
  where n.cid is not null;
  if coalesce(array_length(cands, 1), 0) = 0 then return null; end if;
  chosen := cands[1 + (abs(hashtext(o.id::text)) % array_length(cands, 1))];
  if chosen = c.id then return jsonb_build_object('km', d, 'wave', 1, 'exclusive_until', now() + make_interval(secs => greatest(0, 45 - age))); end if;
  return null;
end $function$

;
CREATE OR REPLACE FUNCTION public.courier_accept(_order uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare c couriers := current_courier(); o orders; d deliveries;
begin
  if c.id is null then raise exception 'Compte livreur non activé.'; end if;
  if not public.courier_device_ok(c) then raise exception 'Ce téléphone n''est pas encore enregistré : enregistrez-le pour recevoir et accepter des commandes.'; end if;
  select * into o from orders where id = _order for update;
  if o.id is null or o.status in ('Annulée', 'Livrée') then raise exception 'Cette commande n''est plus disponible.'; end if;
  select * into d from deliveries where order_id = _order for update;
  if d.id is not null and d.status in ('assigned', 'picked_up', 'in_transit', 'delivered') then
    if d.courier_id = c.id then return courier_order_json(o, d, true); end if;
    raise exception 'Trop tard : un autre livreur a déjà pris cette commande.';
  end if;
  if dispatch_eligible(o, c) is null then raise exception 'Cette commande est proposée en priorité à un livreur plus proche de la boutique.'; end if;
  insert into deliveries (order_id, courier_id, carrier_id, courier_pay, status)
  values (_order, c.id, c.carrier_id, c.pay_per_delivery, 'assigned')
  on conflict (order_id) do update set courier_id = excluded.courier_id, carrier_id = excluded.carrier_id, courier_pay = excluded.courier_pay,
    status = 'assigned', assigned_at = now(), picked_at = null, failed_at = null, updated_at = now()
  returning * into d;
  update couriers set availability = 'busy' where id = c.id and availability = 'available';
  perform add_order_event(_order, 'courier_assigned', 'Livreur affecté : ' || split_part(c.full_name, ' ', 1));
  perform courier_set_order_status(_order, 'preparing');
  return courier_order_json(o, d, true);
end $function$

;
CREATE OR REPLACE FUNCTION public.courier_requests()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare c couriers := current_courier();
begin
  if c.id is null then raise exception 'Compte livreur non activé.'; end if;
  if not public.courier_device_ok(c) then return '[]'::jsonb; end if;
  return coalesce((select jsonb_agg(x.j order by (x.j->>'pickup_km')::double precision nulls last, x.j->>'created_at' desc) from (
    select jsonb_build_object(
      'order_id', o.id, 'order_number', o.order_number, 'created_at', o.created_at,
      'customer_first_name', 'Client',
      'city', o.city, 'district', case when o.shipping_mode = 'agency' then null else o.district end,
      'shipping_mode', o.shipping_mode, 'agency_name', o.shipping_agency_name,
      'agency_depot', (select concat_ws(', ', a.depot_district, a.depot_city) from shipping_agencies a where a.id = o.shipping_agency_id),
      'payment_method', o.payment_method, 'total', o.total_fcfa,
      'to_collect', order_cod_due(o.total_fcfa, o.payment_method, o.prepaid_fcfa),
      'items_count', (select coalesce(sum(i.quantity), 0) from order_items i where i.order_id = o.id and i.seller_status <> 'cancelled'),
      'courier_pay', c.pay_per_delivery,
      'pickup', order_pickup(o.id) - 'seller_id',
      'pickup_km', e->'km', 'wave', e->'wave', 'exclusive_until', e->'exclusive_until') j
    from orders o cross join lateral (select dispatch_eligible(o, c) e) el
    where o.status not in ('Annulée', 'Livrée') and o.created_at > now() - interval '3 days' and coalesce(o.total_fcfa, 0) > 0
      and not exists (select 1 from deliveries d where d.order_id = o.id and d.status in ('assigned', 'picked_up', 'in_transit', 'delivered'))
      and el.e is not null
  ) x), '[]'::jsonb);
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
      -- nouveau téléphone : IMEI + capture obligatoires ; l'ancien est détaché, le téléphone du livreur sera relié à sa prochaine connexion
      if nullif(_p->>'imei_capture_path', '') is null then raise exception 'Ajoutez la capture d''écran de l''IMEI (*#06#) du nouveau téléphone du livreur.'; end if;
      update couriers set imei = regexp_replace(_p->>'imei', '\D', '', 'g'), bound_device_id = null, bound_device_label = null, bound_at = null where id = cid;
      insert into device_change_history (courier_id, old_device_id, old_label, old_imei, new_imei, capture_path, actor, changed_by)
      values (cid, ex.bound_device_id, ex.bound_device_label, ex.imei, regexp_replace(_p->>'imei', '\D', '', 'g'), _p->>'imei_capture_path', 'entreprise', auth.uid());
    end if;
    if nullif(_p->>'imei_capture_path', '') is not null then
      update couriers set network_docs = coalesce(network_docs, '{}'::jsonb) || jsonb_build_object('imei_capture', _p->>'imei_capture_path') where id = cid;
    end if;
    perform public.net_log('company_edit_courier', 'courier', cid);
  end if;
  return jsonb_build_object('id', cid);
end $function$

;
