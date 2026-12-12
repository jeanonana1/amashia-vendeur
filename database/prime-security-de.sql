-- =====================================================================
-- Amachia Prime — Sécurité, étapes D + E
-- D : « Déclarer un vol / colis détourné » en un clic (blocage, gel des gains,
--     révocation du téléphone, fiche d'incident figée, suivi « transmis aux autorités »).
-- E : détection automatique d'anomalies sur les courses Prime + données de la page
--     AMASHIA SECURITY TRACKER (tous les livreurs, dossier de sécurité).
-- Amachia ne localise pas un téléphone : la localisation réseau est demandée par les
-- autorités (MTN / Orange) sur procédure légale ; Amachia fournit le dossier.
-- Migration ADDITIVE.
-- =====================================================================

alter table public.couriers
  add column if not exists earnings_frozen boolean not null default false,
  add column if not exists frozen_at timestamptz,
  add column if not exists blocked_at timestamptz,
  add column if not exists blocked_reason text;

alter table public.security_settings
  add column if not exists undelivered_after_min integer not null default 180,
  add column if not exists mission_gps_lost_min integer not null default 15;

-- 1) Incidents de sécurité (vol / colis détourné)
create table if not exists public.security_incidents (
  id uuid primary key default gen_random_uuid(),
  ref text unique not null,
  courier_id uuid not null,
  request_id uuid, order_id uuid,
  kind text not null default 'vol' check (kind in ('vol', 'detournement', 'autre')),
  description text,
  status text not null default 'declare' check (status in ('declare', 'transmis_autorites', 'en_enquete', 'clos')),
  authority text, authority_ref text, transmitted_at timestamptz,
  snapshot jsonb not null,           -- fiche figée au moment de la déclaration
  created_by uuid, created_at timestamptz not null default now(),
  closed_at timestamptz, closing_note text
);
alter table public.security_incidents enable row level security;
revoke all on public.security_incidents from anon, authenticated;
drop trigger if exists security_incidents_no_delete on public.security_incidents;
create trigger security_incidents_no_delete before delete on public.security_incidents for each row execute function public.handover_append_only();

create table if not exists public.security_incident_events (
  id bigint generated always as identity primary key,
  incident_id uuid not null,
  action text not null, note text, by_user uuid, at timestamptz not null default now()
);
alter table public.security_incident_events enable row level security;
revoke all on public.security_incident_events from anon, authenticated;
drop trigger if exists security_incident_events_no_change on public.security_incident_events;
create trigger security_incident_events_no_change before update or delete on public.security_incident_events for each row execute function public.handover_append_only();

-- 2) Fiche de sécurité d'un livreur (identité, téléphone, mission, position, preuves)
create or replace function public.security_courier_snapshot(_courier uuid, _request uuid default null, _order uuid default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare c couriers; r delivery_requests; d deliveries;
begin
  select * into c from couriers where id = _courier;
  if c.id is null then return null; end if;
  if _request is not null then select * into r from delivery_requests where id = _request; end if;
  if r.id is null then select * into r from delivery_requests where courier_id = c.id and status in ('accepte', 'en_route') order by updated_at desc limit 1; end if;
  if _order is not null then select * into d from deliveries where order_id = _order; end if;
  if d.id is null and r.id is null then select * into d from deliveries where courier_id = c.id and status in ('assigned', 'picked_up', 'in_transit') order by assigned_at desc nulls last limit 1; end if;
  return jsonb_build_object(
    'generated_at', now(),
    'identity', jsonb_build_object('full_name', c.full_name, 'first_name', c.first_name, 'last_name', c.last_name, 'birth_date', c.birth_date,
      'phone', c.phone, 'email', c.email, 'id_number', c.id_number, 'courier_code', c.courier_code, 'photo', c.photo_url, 'city', c.city,
      'kind', coalesce(c.network_kind, case when c.carrier_id is null then 'independant' else 'entreprise' end),
      'company', (select jsonb_build_object('name', k.name, 'manager', k.manager_name, 'phone', k.phone, 'rccm_niu', k.rccm_niu, 'address', k.hq_address) from carriers k where k.id = c.carrier_id),
      'vehicle', jsonb_build_object('type', c.vehicle_type, 'brand', c.vehicle_brand, 'plate', c.vehicle_plate, 'color', c.vehicle_color),
      'guarantor', jsonb_build_object('name', c.guarantor_name, 'phone', c.guarantor_phone, 'relation', c.guarantor_relation, 'address', c.guarantor_address, 'id_number', c.guarantor_id_number),
      'documents', jsonb_build_object('id_front', c.id_front_path, 'id_back', c.id_back_path, 'net_docs', c.network_docs)),
    'device', jsonb_build_object('bound_label', c.bound_device_label, 'bound_device_id', c.bound_device_id, 'bound_at', c.bound_at,
      'imei_declared', c.imei, 'imei_capture', c.network_docs->>'imei_capture',
      'phones', coalesce((select jsonb_agg(jsonb_build_object('device', p.device_id, 'manufacturer', p.manufacturer, 'model', p.model, 'android', p.android, 'imei', p.imei, 'first_seen', p.first_seen_at, 'last_seen', p.last_seen_at) order by p.last_seen_at desc) from courier_phones p where p.courier_id = c.id), '[]'::jsonb),
      'history', coalesce((select jsonb_agg(jsonb_build_object('at', h.at, 'actor', h.actor, 'old', h.old_label, 'new', h.new_label, 'old_imei', h.old_imei, 'new_imei', h.new_imei) order by h.at desc) from device_change_history h where h.courier_id = c.id), '[]'::jsonb)),
    'last_position', jsonb_build_object('lat', c.last_lat, 'lng', c.last_lng, 'at', c.last_loc_at),
    'prime_mission', case when r.id is not null then jsonb_build_object('tracking_code', r.tracking_code, 'status', r.status, 'accepted_at', r.accepted_at, 'picked_at', r.picked_at,
        'pickup', jsonb_build_object('district', (select name from cm_districts where id = r.pickup_district_id), 'address', r.pickup_address, 'lat', r.pickup_lat, 'lng', r.pickup_lng),
        'dropoff', jsonb_build_object('district', (select name from cm_districts where id = r.dropoff_district_id), 'address', r.dropoff_address),
        'sender', jsonb_build_object('name', r.sender_name, 'phone', r.sender_phone), 'recipient', jsonb_build_object('name', r.recipient_name, 'phone', r.recipient_phone),
        'parcel', jsonb_build_object('size', r.parcel_size, 'description', r.parcel_description, 'value', r.declared_value, 'photo', r.parcel_photo, 'proof_photo', r.pickup_proof_photo),
        'pickup_scan', jsonb_build_object('lat', r.pickup_scan_lat, 'lng', r.pickup_scan_lng, 'distance_m', r.pickup_scan_distance_m, 'verified_at', r.pickup_verified_at, 'confirmed_at', r.pickup_confirmed_at),
        'handover_events', coalesce((select jsonb_agg(jsonb_build_object('at', e.created_at, 'type', e.type, 'lat', e.lat, 'lng', e.lng, 'device', e.device_id) order by e.id) from handover_events e where e.request_id = r.id), '[]'::jsonb)) end,
    'marketplace_mission', case when d.id is not null then jsonb_build_object('order_id', d.order_id, 'order_number', (select order_number from orders where id = d.order_id), 'status', d.status,
        'assigned_at', d.assigned_at, 'picked_at', d.picked_at,
        'route', coalesce((select jsonb_agg(jsonb_build_object('lat', l.lat, 'lng', l.lng, 'at', l.recorded_at) order by l.recorded_at) from (select * from driver_locations l where l.courier_id = c.id and (l.delivery_id = d.id or l.order_id = d.order_id) order by recorded_at desc limit 500) l), '[]'::jsonb)) end,
    'mission_route', coalesce((select jsonb_agg(jsonb_build_object('lat', l.lat, 'lng', l.lng, 'at', l.recorded_at) order by l.recorded_at)
      from (select * from driver_locations l where l.courier_id = c.id and r.id is not null and l.recorded_at >= coalesce(r.accepted_at, now() - interval '6 hours') order by recorded_at desc limit 500) l), '[]'::jsonb));
end $$;
revoke all on function public.security_courier_snapshot(uuid, uuid, uuid) from public, anon, authenticated;

-- 3) Bouton « Déclarer un vol / colis détourné »
create or replace function public.admin_declare_theft(_courier uuid, _request uuid default null, _order uuid default null, _kind text default 'vol', _description text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers; snap jsonb; ref text; iid uuid;
begin
  perform public.admin_guard('admin_declare_theft');
  select * into c from couriers where id = _courier;
  if c.id is null then raise exception 'Livreur introuvable.'; end if;
  if coalesce(_kind, '') not in ('vol', 'detournement', 'autre') then raise exception 'Type d''incident invalide.'; end if;
  -- fiche figée AVANT toute modification
  snap := public.security_courier_snapshot(c.id, _request, _order);
  -- blocage du compte + gel des gains + révocation du téléphone
  update couriers set status = 'suspended', availability = 'offline', blocked_at = now(), blocked_reason = left(coalesce(_description, _kind), 300),
    earnings_frozen = true, frozen_at = now(), bound_device_id = null, bound_device_label = null, bound_at = null
  where id = c.id;
  update courier_session_devices set registered = false, updated_at = now() where courier_id = c.id;
  delete from courier_push_tokens where courier_id = c.id;
  insert into device_change_history (courier_id, old_device_id, old_label, old_imei, new_imei, actor, changed_by)
  values (c.id, c.bound_device_id, c.bound_device_label, c.imei, c.imei, 'admin', auth.uid());
  ref := 'INC-' || to_char(now(), 'YYMMDD') || '-' || upper(substr(md5(gen_random_uuid()::text), 1, 5));
  insert into security_incidents (ref, courier_id, request_id, order_id, kind, description, snapshot, created_by)
  values (ref, c.id, coalesce(_request, (select q.id from delivery_requests q where q.tracking_code = snap->'prime_mission'->>'tracking_code')), _order, _kind, left(nullif(btrim(coalesce(_description, '')), ''), 2000), snap, auth.uid())
  returning id into iid;
  insert into security_incident_events (incident_id, action, note, by_user) values (iid, 'declare', 'Compte bloqué, gains gelés, téléphone révoqué', auth.uid());
  insert into security_alerts (courier_id, request_id, kind, detail) values (c.id, _request, 'incident_declare', jsonb_build_object('courier', c.full_name, 'courier_code', c.courier_code, 'ref', ref));
  perform public.net_log('security_incident_declare', 'courier', c.id, ref);
  return jsonb_build_object('ok', true, 'id', iid, 'ref', ref);
end $$;

create or replace function public.admin_security_incidents() returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_security_incidents');
  return coalesce((select jsonb_agg(jsonb_build_object('id', i.id, 'ref', i.ref, 'kind', i.kind, 'status', i.status, 'created_at', i.created_at, 'description', i.description,
      'authority', i.authority, 'authority_ref', i.authority_ref, 'transmitted_at', i.transmitted_at,
      'courier', i.snapshot->'identity'->>'full_name', 'courier_code', i.snapshot->'identity'->>'courier_code', 'courier_id', i.courier_id,
      'blocked', (select c.status = 'suspended' from couriers c where c.id = i.courier_id)) order by i.created_at desc) from security_incidents i), '[]'::jsonb);
end $$;

create or replace function public.admin_security_incident(_id uuid) returns jsonb language plpgsql security definer set search_path = public as $$
declare i security_incidents;
begin
  perform public.admin_guard('admin_security_incident');
  select * into i from security_incidents where id = _id;
  if i.id is null then raise exception 'Incident introuvable.'; end if;
  perform public.net_log('security_incident_view', 'incident', i.id, i.ref);
  return to_jsonb(i) || jsonb_build_object('events', coalesce((select jsonb_agg(jsonb_build_object('at', e.at, 'action', e.action, 'note', e.note,
    'by', (select coalesce(s.full_name, s.email) from admin_staff s where s.user_id = e.by_user)) order by e.at) from security_incident_events e where e.incident_id = i.id), '[]'::jsonb));
end $$;

create or replace function public.admin_update_incident(_id uuid, _status text, _authority text default null, _authority_ref text default null, _note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare i security_incidents;
begin
  perform public.admin_guard('admin_update_incident');
  if _status not in ('declare', 'transmis_autorites', 'en_enquete', 'clos') then raise exception 'Statut invalide.'; end if;
  update security_incidents set status = _status,
    authority = coalesce(nullif(btrim(coalesce(_authority, '')), ''), authority), authority_ref = coalesce(nullif(btrim(coalesce(_authority_ref, '')), ''), authority_ref),
    transmitted_at = case when _status = 'transmis_autorites' and transmitted_at is null then now() else transmitted_at end,
    closed_at = case when _status = 'clos' then now() else null end, closing_note = case when _status = 'clos' then left(_note, 1000) else closing_note end
  where id = _id returning * into i;
  if i.id is null then raise exception 'Incident introuvable.'; end if;
  insert into security_incident_events (incident_id, action, note, by_user) values (i.id, _status, left(nullif(btrim(coalesce(_note, '')), ''), 1000), auth.uid());
  perform public.net_log('security_incident_update', 'incident', i.id, i.ref || ' → ' || _status);
  return public.admin_security_incident(i.id);
end $$;

-- débloquer après enquête (le livreur devra enregistrer à nouveau son téléphone)
create or replace function public.admin_unblock_courier(_courier uuid, _note text, _unfreeze boolean default true)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_unblock_courier');
  if length(btrim(coalesce(_note, ''))) < 5 then raise exception 'Indiquez la conclusion de l''enquête.'; end if;
  update couriers set status = 'active', blocked_at = null, blocked_reason = null,
    earnings_frozen = case when _unfreeze then false else earnings_frozen end, frozen_at = case when _unfreeze then null else frozen_at end
  where id = _courier;
  if not found then raise exception 'Livreur introuvable.'; end if;
  perform public.net_log('security_courier_unblock', 'courier', _courier, left(_note, 200));
  return jsonb_build_object('ok', true);
end $$;

-- gains gelés : aucun paiement au livreur
create or replace function public.courier_payout_guard() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if exists (select 1 from couriers c where c.id = new.courier_id and c.earnings_frozen) then
    raise exception 'Gains gelés : ce livreur fait l''objet d''un incident de sécurité.';
  end if;
  return new;
end $$;
drop trigger if exists courier_payouts_frozen on public.courier_payouts;
create trigger courier_payouts_frozen before insert on public.courier_payouts for each row execute function public.courier_payout_guard();

-- 4) Anomalies des courses Prime (toutes les 5 minutes)
create or replace function public.security_scan_anomalies() returns integer language plpgsql security definer set search_path = public as $$
declare s security_settings; r record; n int := 0;
begin
  select * into s from security_settings where id = 1;
  -- colis récupéré mais pas livré dans le délai
  for r in select q.*, c.full_name, c.courier_code from delivery_requests q join couriers c on c.id = q.courier_id
           where q.status = 'en_route' and q.picked_at < now() - make_interval(mins => s.undelivered_after_min)
             and not exists (select 1 from security_alerts a where a.request_id = q.id and a.kind = 'non_livre_delai') loop
    insert into security_alerts (request_id, courier_id, kind, detail) values (r.id, r.courier_id, 'non_livre_delai',
      jsonb_build_object('courier', r.full_name, 'courier_code', r.courier_code, 'picked_at', r.picked_at, 'minutes', round(extract(epoch from now() - r.picked_at) / 60)));
    n := n + 1;
  end loop;
  -- GPS coupé pendant une mission (colis à bord)
  for r in select q.id, q.courier_id, c.full_name, c.courier_code, c.last_lat, c.last_lng, c.last_loc_at from delivery_requests q join couriers c on c.id = q.courier_id
           where q.status = 'en_route' and (c.last_loc_at is null or c.last_loc_at < now() - make_interval(mins => s.mission_gps_lost_min))
             and not exists (select 1 from security_alerts a where a.request_id = q.id and a.kind = 'gps_coupe_mission' and a.created_at > now() - interval '1 hour') loop
    insert into security_alerts (request_id, courier_id, kind, detail) values (r.id, r.courier_id, 'gps_coupe_mission',
      jsonb_build_object('courier', r.full_name, 'courier_code', r.courier_code, 'last_lat', r.last_lat, 'last_lng', r.last_lng, 'last_at', r.last_loc_at));
    n := n + 1;
  end loop;
  return n;
end $$;
revoke all on function public.security_scan_anomalies() from public, anon, authenticated;
do $$ begin
  if exists (select 1 from cron.job where jobname = 'security-anomalies') then perform cron.unschedule('security-anomalies'); end if;
  perform cron.schedule('security-anomalies', '*/5 * * * *', 'select public.security_scan_anomalies()');
end $$;

-- 5) AMASHIA SECURITY TRACKER : tous les livreurs
create or replace function public.admin_security_tracker() returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_security_tracker');
  perform public.net_log('security_tracker_view', 'tracker', null, null);
  return jsonb_build_object(
    'couriers', coalesce((select jsonb_agg(x order by (x->>'open_alerts')::int desc, x->>'name') from (
      select jsonb_build_object('id', c.id, 'name', c.full_name, 'code', c.courier_code, 'photo', c.photo_url, 'city', c.city, 'phone', c.phone,
        'kind', coalesce(c.network_kind, case when c.carrier_id is null then 'independant' else 'entreprise' end),
        'company', (select name from carriers where id = c.carrier_id), 'status', c.status, 'network_status', c.network_status,
        'availability', c.availability, 'active_from', c.active_from, 'blocked_at', c.blocked_at, 'earnings_frozen', c.earnings_frozen,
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
end $$;

create or replace function public.admin_courier_security_file(_courier uuid) returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_courier_security_file');
  perform public.net_log('security_file_view', 'courier', _courier, null);
  return public.security_courier_snapshot(_courier) || jsonb_build_object(
    'reputation', public.courier_reputation(_courier),
    'ratings', coalesce((select jsonb_agg(jsonb_build_object('at', created_at, 'stars', stars, 'source', source, 'comment', comment) order by created_at desc) from (select * from driver_ratings where courier_id = _courier order by created_at desc limit 30) t), '[]'::jsonb),
    'alerts', coalesce((select jsonb_agg(jsonb_build_object('at', created_at, 'kind', kind, 'status', status) order by created_at desc) from (select * from security_alerts where courier_id = _courier order by created_at desc limit 50) t), '[]'::jsonb),
    'incidents', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'ref', ref, 'status', status, 'at', created_at)) from security_incidents where courier_id = _courier), '[]'::jsonb),
    'status', (select jsonb_build_object('status', status, 'blocked_at', blocked_at, 'blocked_reason', blocked_reason, 'earnings_frozen', earnings_frozen, 'active_from', active_from) from couriers where id = _courier));
end $$;

insert into admin_fn_sections (fn, sections) values
  ('admin_declare_theft', array['livreurs']), ('admin_security_incidents', array['livreurs']), ('admin_security_incident', array['livreurs']),
  ('admin_update_incident', array['livreurs']), ('admin_unblock_courier', array['livreurs']), ('admin_security_tracker', array['livreurs']),
  ('admin_courier_security_file', array['livreurs'])
on conflict (fn) do update set sections = excluded.sections;
grant execute on function public.admin_declare_theft(uuid, uuid, uuid, text, text), public.admin_security_incidents(), public.admin_security_incident(uuid),
  public.admin_update_incident(uuid, text, text, text, text), public.admin_unblock_courier(uuid, text, boolean), public.admin_security_tracker(),
  public.admin_courier_security_file(uuid) to authenticated;
revoke execute on function public.admin_declare_theft(uuid, uuid, uuid, text, text), public.admin_security_incidents(), public.admin_security_incident(uuid),
  public.admin_update_incident(uuid, text, text, text, text), public.admin_unblock_courier(uuid, text, boolean), public.admin_security_tracker(),
  public.admin_courier_security_file(uuid) from anon;
