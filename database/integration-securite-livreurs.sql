-- =====================================================================================
-- Sécurité des colis confiés aux livreurs (ajouts uniquement, aucune donnée supprimée)
--   1. Alerte « signal perdu » : colis en main (récupéré, pas encore livré) et plus aucune position reçue depuis
--      N minutes (téléphone éteint, GPS coupé, plus de réseau, application fermée) ou consentement retiré.
--      Vérification chaque minute par le serveur ; notification push aux administrateurs « livreurs ».
--      La pause de nuit est respectée : aucune alerte pendant la pause ; le délai repart à la fin de la pause.
--   2. Dossier incident : toutes les preuves d'une commande figées dans un dossier conservé (au-delà des 30 jours
--      de conservation des positions), consultable et imprimable en PDF par l'admin. Chaque création est journalisée.
--   3. Pièce d'identité recto-verso (stockage privé) et garant du livreur.
-- =====================================================================================

alter table public.tracking_settings add column if not exists signal_lost_min integer not null default 10;

-- ───────────── 1. Signal perdu ─────────────
create table if not exists public.courier_signal_events (
  id uuid primary key default gen_random_uuid(),
  courier_id uuid not null references public.couriers(id),
  delivery_id uuid references public.deliveries(id),
  order_id uuid references public.orders(id),
  reason text not null check (reason in ('no_position', 'consent_withdrawn')),
  last_lat double precision,
  last_lng double precision,
  last_at timestamptz,               -- dernière position reçue (ou heure de récupération du colis)
  detected_at timestamptz not null default now(),
  restored_at timestamptz,           -- fin de l'alerte
  restored_reason text check (restored_reason in ('position_back', 'delivery_closed')),
  restored_lat double precision,
  restored_lng double precision,
  pushed_at timestamptz,
  ack_by uuid,
  ack_at timestamptz
);
create unique index if not exists courier_signal_events_open on public.courier_signal_events(delivery_id) where restored_at is null;
create index if not exists courier_signal_events_courier on public.courier_signal_events(courier_id, detected_at desc);
create index if not exists courier_signal_events_order on public.courier_signal_events(order_id);
alter table public.courier_signal_events enable row level security;
revoke all on public.courier_signal_events from anon, authenticated;

-- fin de la dernière pause de nuit (heure du Cameroun)
create or replace function public.tracking_last_pause_end(_t timestamptz) returns timestamptz
language sql stable security definer set search_path to 'public' as $$
  select case when x > _t then x - interval '1 day' else x end
  from (select (((_t at time zone s.tz)::date + s.pause_end) at time zone s.tz) x from tracking_settings s where s.id = 1) q
$$;

-- destinataires des alertes push : administrateurs ayant accès aux livreurs
create or replace function public.push_section_recipients(_section text) returns table (endpoint text, p256dh text, auth text)
language sql stable security definer set search_path to 'public' as $$
  select s.endpoint, s.p256dh, s.auth from admin_push_subscriptions s
  join admin_staff st on st.user_id = s.user_id and st.status = 'active'
  join user_roles r on r.user_id = s.user_id and r.role = 'admin'
  where st.is_super or _section = any(st.permissions);
$$;
revoke all on function public.push_section_recipients(text) from public, anon, authenticated;

-- vérification (chaque minute)
create or replace function public.signal_watch_tick() returns integer
language plpgsql security definer set search_path to 'public' as $$
declare s tracking_settings; r record; n int := 0; ev uuid; ref timestamptz; pend timestamptz;
begin
  select * into s from tracking_settings where id = 1;
  -- fin d'alerte : position revenue, ou livraison terminée
  update courier_signal_events e set restored_at = p.recorded_at, restored_reason = 'position_back', restored_lat = p.lat, restored_lng = p.lng
    from (select distinct on (e2.id) e2.id, l.lat, l.lng, l.recorded_at
            from courier_signal_events e2 join driver_locations l on l.courier_id = e2.courier_id and l.received_at > e2.detected_at
           where e2.restored_at is null order by e2.id, l.recorded_at) p
   where e.id = p.id and e.restored_at is null;
  update courier_signal_events e set restored_at = now(), restored_reason = 'delivery_closed'
    from deliveries d where e.restored_at is null and d.id = e.delivery_id and d.status not in ('picked_up', 'in_transit');

  if tracking_in_pause(now()) then return 0; end if;
  pend := tracking_last_pause_end(now());
  for r in
    select d.id did, d.order_id, d.courier_id, d.picked_at, d.assigned_at,
           lp.lat, lp.lng, lp.recorded_at, courier_consent_ok(d.courier_id) consent_ok
      from deliveries d
      left join lateral (select l.lat, l.lng, l.recorded_at from driver_locations l where l.courier_id = d.courier_id
                         order by l.recorded_at desc limit 1) lp on true
     where d.status in ('picked_up', 'in_transit') and d.courier_id is not null
       and not exists (select 1 from courier_signal_events e where e.delivery_id = d.id and e.restored_at is null)
  loop
    ref := greatest(coalesce(r.recorded_at, '-infinity'), coalesce(r.picked_at, r.assigned_at, '-infinity'), pend);
    if ref < now() - make_interval(mins => s.signal_lost_min) then
      insert into courier_signal_events (courier_id, delivery_id, order_id, reason, last_lat, last_lng, last_at)
      values (r.courier_id, r.did, r.order_id, case when r.consent_ok then 'no_position' else 'consent_withdrawn' end,
              r.lat, r.lng, coalesce(r.recorded_at, r.picked_at))
      on conflict do nothing returning id into ev;
      if ev is not null then
        n := n + 1;
        begin
          perform net.http_post(url := 'https://oawobzuyjkcnmaorqfmh.supabase.co/functions/v1/order-push',
            body := jsonb_build_object('signal_event_id', ev), headers := '{"Content-Type": "application/json"}'::jsonb,
            timeout_milliseconds := 8000);
        exception when others then null; -- une alerte push manquée ne bloque rien : l'alerte reste visible dans l'admin
        end;
      end if;
    end if;
  end loop;
  return n;
end $$;
revoke all on function public.signal_watch_tick() from public, anon, authenticated;

-- texte d'une alerte (utilisé par l'admin et la notification push)
create or replace function public.signal_event_json(_e courier_signal_events) returns jsonb
language sql stable security definer set search_path to 'public' as $$
  select jsonb_build_object('id', _e.id, 'courier_id', c.id, 'courier', c.full_name, 'code', c.courier_code, 'phone', c.phone,
    'order_id', o.id, 'order_number', o.order_number, 'reason', _e.reason,
    'text', case _e.reason when 'consent_withdrawn' then 'Localisation retirée par le livreur avec un colis en main'
                           else 'Plus aucune position reçue avec un colis en main' end,
    'last', case when _e.last_lat is not null then jsonb_build_object('lat', _e.last_lat, 'lng', _e.last_lng) end,
    'last_at', _e.last_at, 'detected_at', _e.detected_at, 'restored_at', _e.restored_at, 'restored_reason', _e.restored_reason,
    'restored', case when _e.restored_lat is not null then jsonb_build_object('lat', _e.restored_lat, 'lng', _e.restored_lng) end,
    'minutes', round(extract(epoch from (coalesce(_e.restored_at, now()) - coalesce(_e.last_at, _e.detected_at))) / 60),
    'ack_at', _e.ack_at, 'ack_by', (select coalesce(st.full_name, st.email) from admin_staff st where st.user_id = _e.ack_by))
  from couriers c left join orders o on o.id = _e.order_id where c.id = _e.courier_id
$$;
revoke all on function public.signal_event_json(courier_signal_events) from public, anon, authenticated;

-- pour la notification push (appelée par la fonction serveur avec la clé de service uniquement)
create or replace function public.signal_event_push(_id uuid) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare e courier_signal_events;
begin
  update courier_signal_events set pushed_at = now() where id = _id and pushed_at is null and restored_at is null returning * into e;
  if e.id is null then return null; end if;
  return signal_event_json(e);
end $$;
revoke all on function public.signal_event_push(uuid) from public, anon, authenticated;

-- admin : alertes en cours (et récentes)
create or replace function public.admin_signal_events(_all boolean default false) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
begin
  perform admin_guard('admin_signal_events');
  return jsonb_build_object(
    'open', (select coalesce(jsonb_agg(signal_event_json(e) order by e.detected_at desc), '[]'::jsonb) from courier_signal_events e where e.restored_at is null),
    'recent', case when _all then (select coalesce(jsonb_agg(signal_event_json(e) order by e.detected_at desc), '[]'::jsonb)
                from (select * from courier_signal_events where restored_at is not null order by detected_at desc limit 50) e) end,
    'signal_lost_min', (select signal_lost_min from tracking_settings where id = 1));
end $$;

create or replace function public.admin_signal_ack(_id uuid) returns void
language plpgsql security definer set search_path to 'public' as $$
begin
  perform admin_guard('admin_signal_ack');
  update courier_signal_events set ack_by = auth.uid(), ack_at = now() where id = _id and ack_at is null;
end $$;

create or replace function public.admin_signal_settings(_min integer) returns void
language plpgsql security definer set search_path to 'public' as $$
begin
  perform admin_guard('admin_signal_settings');
  update tracking_settings set signal_lost_min = least(120, greatest(3, _min)), updated_at = now() where id = 1;
end $$;

-- état côté livreur : l'application affiche un bandeau rouge tant qu'une alerte est ouverte
create or replace function public.courier_signal_state() returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare c uuid := current_courier();
begin
  if c is null then return jsonb_build_object('lost', false); end if;
  return jsonb_build_object('lost', exists (select 1 from courier_signal_events where courier_id = c and restored_at is null));
end $$;
revoke all on function public.courier_signal_state() from public, anon;
grant execute on function public.courier_signal_state() to authenticated;

-- ───────────── 3. Pièce d'identité + garant ─────────────
alter table public.couriers add column if not exists id_front_path text;
alter table public.couriers add column if not exists id_back_path text;
alter table public.couriers add column if not exists guarantor_name text;
alter table public.couriers add column if not exists guarantor_phone text;
alter table public.couriers add column if not exists guarantor_relation text;
alter table public.couriers add column if not exists guarantor_address text;
alter table public.couriers add column if not exists guarantor_id_number text;

insert into storage.buckets (id, name, public) values ('courier-docs', 'courier-docs', false) on conflict (id) do nothing;
drop policy if exists "courier-docs: equipe lit" on storage.objects;
create policy "courier-docs: equipe lit" on storage.objects for select to authenticated using (bucket_id = 'courier-docs' and staff_can('livreurs'));
drop policy if exists "courier-docs: equipe envoie" on storage.objects;
create policy "courier-docs: equipe envoie" on storage.objects for insert to authenticated with check (bucket_id = 'courier-docs' and staff_can('livreurs'));

create or replace function public.admin_courier_security(_courier uuid, _s jsonb default null) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare c couriers; ph text;
begin
  perform admin_guard('admin_courier_security');
  if _s is not null then
    ph := regexp_replace(coalesce(_s->>'guarantor_phone', ''), '\D', '', 'g');
    if ph <> '' and ph !~ '^6\d{8}$' then raise exception 'Téléphone du garant : 9 chiffres commençant par 6.'; end if;
    if coalesce(_s->>'id_front_path', '') <> '' and (_s->>'id_front_path') !~ '^couriers/' then raise exception 'Fichier invalide.'; end if;
    if coalesce(_s->>'id_back_path', '') <> '' and (_s->>'id_back_path') !~ '^couriers/' then raise exception 'Fichier invalide.'; end if;
    update couriers set
      id_front_path = coalesce(nullif(_s->>'id_front_path', ''), id_front_path),
      id_back_path = coalesce(nullif(_s->>'id_back_path', ''), id_back_path),
      guarantor_name = nullif(btrim(_s->>'guarantor_name'), ''),
      guarantor_phone = nullif(ph, ''),
      guarantor_relation = nullif(btrim(_s->>'guarantor_relation'), ''),
      guarantor_address = nullif(btrim(_s->>'guarantor_address'), ''),
      guarantor_id_number = nullif(btrim(_s->>'guarantor_id_number'), '')
    where id = _courier;
  end if;
  select * into c from couriers where id = _courier;
  if c.id is null then raise exception 'Livreur introuvable.'; end if;
  return jsonb_build_object('id_front_path', c.id_front_path, 'id_back_path', c.id_back_path, 'id_number', c.id_number,
    'guarantor_name', c.guarantor_name, 'guarantor_phone', c.guarantor_phone, 'guarantor_relation', c.guarantor_relation,
    'guarantor_address', c.guarantor_address, 'guarantor_id_number', c.guarantor_id_number,
    'complete', c.id_front_path is not null and c.id_back_path is not null and c.guarantor_name is not null and c.guarantor_phone is not null);
end $$;

-- liste rapide : dossiers incomplets (pour l'admin)
create or replace function public.admin_courier_security_status() returns jsonb
language plpgsql security definer set search_path to 'public' as $$
begin
  perform admin_guard('admin_courier_security_status');
  return (select coalesce(jsonb_object_agg(id, jsonb_build_object('id_doc', id_front_path is not null and id_back_path is not null,
      'guarantor', guarantor_name is not null and guarantor_phone is not null)), '{}'::jsonb) from couriers);
end $$;

-- ───────────── 2. Dossier incident ─────────────
create table if not exists public.incident_dossiers (
  id uuid primary key default gen_random_uuid(),
  ref text not null unique default ('INC-' || to_char(now() at time zone 'Africa/Douala', 'YYYYMMDD') || '-' || upper(substr(md5(random()::text), 1, 5))),
  order_id uuid not null references public.orders(id),
  courier_id uuid references public.couriers(id),
  reason text,
  data jsonb not null,
  created_by uuid,
  created_at timestamptz not null default now()
);
create index if not exists incident_dossiers_order on public.incident_dossiers(order_id, created_at desc);
alter table public.incident_dossiers enable row level security;
revoke all on public.incident_dossiers from anon, authenticated;

create or replace function public.admin_incident_dossier_create(_order uuid, _reason text default null) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare o orders; d deliveries; c couriers; t0 timestamptz; t1 timestamptz; data jsonb; rid uuid; rref text;
begin
  perform admin_guard('admin_incident_dossier_create');
  select * into o from orders where id = _order;
  if o.id is null then raise exception 'Commande introuvable.'; end if;
  select * into d from deliveries where order_id = o.id and courier_id is not null order by assigned_at desc nulls last limit 1;
  if d.id is null then raise exception 'Aucun livreur n''a été assigné à cette commande.'; end if;
  select * into c from couriers where id = d.courier_id;
  t0 := coalesce(d.assigned_at, o.created_at) - interval '15 minutes';
  t1 := coalesce(d.delivered_at, d.failed_at, now()) + interval '15 minutes';
  data := jsonb_build_object(
    'generated_at', now(),
    'generated_by', (select coalesce(st.full_name, st.email) from admin_staff st where st.user_id = auth.uid()),
    'order', jsonb_build_object('number', o.order_number, 'created_at', o.created_at, 'total', o.total_fcfa, 'payment_method', o.payment_method,
       'status', o.status, 'customer', o.full_name, 'phone', o.contact_phone, 'city', o.city, 'district', o.district,
       'address', regexp_replace(coalesce(o.address_details, ''), '\s*GPS:\s*-?[\d.]+,\s*-?[\d.]+', ''),
       'gps', (select jsonb_build_object('lat', g[1]::float8, 'lng', g[2]::float8) from regexp_match(coalesce(o.address_details, ''), 'GPS:\s*(-?[\d.]+),\s*(-?[\d.]+)') g where g is not null)),
    'items', (select coalesce(jsonb_agg(jsonb_build_object('title', i.product_title, 'qty', i.quantity, 'unit_price', coalesce(i.client_unit_price_fcfa, i.unit_price_fcfa),
         'color', i.color, 'size', i.size, 'sku', i.sku, 'seller', s.name) order by i.created_at), '[]'::jsonb)
       from order_items i left join sellers s on s.id = i.seller_id where i.order_id = o.id and not coalesce(i.superseded, false)),
    'sellers', (select coalesce(jsonb_agg(distinct jsonb_build_object('name', s.name, 'phone', to_jsonb(sp)->>'phone',
         'address', coalesce(nullif(s.pickup_address, ''),
           case when coalesce(to_jsonb(sp)->>'shop_address', '') ~ '^\s*-?[0-9.]+\s*,\s*-?[0-9.]+\s*$' then null else nullif(to_jsonb(sp)->>'shop_address', '') end,
           nullif(concat_ws(', ', to_jsonb(sp)->>'neighborhood', coalesce(to_jsonb(sp)->>'city', s.city)), '')),
         'lat', s.pickup_lat, 'lng', s.pickup_lng)), '[]'::jsonb)
       from order_items i join sellers s on s.id = i.seller_id left join seller_profiles sp on sp.id = s.owner_id where i.order_id = o.id),
    'courier', jsonb_build_object('name', c.full_name, 'code', c.courier_code, 'phone', c.phone, 'email', c.email, 'photo_url', c.photo_url,
       'id_number', c.id_number, 'id_front_path', c.id_front_path, 'id_back_path', c.id_back_path, 'city', c.city,
       'vehicle', jsonb_build_object('type', c.vehicle_type, 'brand', c.vehicle_brand, 'plate', c.vehicle_plate, 'color', c.vehicle_color),
       'since', c.created_at, 'status', c.status,
       'guarantor', jsonb_build_object('name', c.guarantor_name, 'phone', c.guarantor_phone, 'relation', c.guarantor_relation,
         'address', c.guarantor_address, 'id_number', c.guarantor_id_number),
       'phones', (select coalesce(jsonb_agg(jsonb_build_object('manufacturer', p.manufacturer, 'model', p.model, 'android', p.android, 'imei', p.imei,
           'device_id', p.device_id, 'first_seen_at', p.first_seen_at, 'last_seen_at', p.last_seen_at) order by p.first_seen_at), '[]'::jsonb)
           from courier_phones p where p.courier_id = c.id),
       'deliveries_done', (select count(*) from deliveries x where x.courier_id = c.id and x.status = 'delivered'),
       'incidents', (select count(*) from courier_incidents x where x.courier_id = c.id)),
    'delivery', jsonb_build_object('status', d.status, 'assigned_at', d.assigned_at, 'picked_at', d.picked_at, 'delivered_at', d.delivered_at,
       'failed_at', d.failed_at, 'validation_method', d.validation_method, 'validated_at', d.validated_at, 'note', d.note,
       'cash_collected', d.cash_collected, 'proof', case when d.proof_lat is not null then jsonb_build_object('lat', d.proof_lat, 'lng', d.proof_lng, 'at', d.proof_at) end),
    'scans', (select coalesce(jsonb_agg(jsonb_build_object('title', i.product_title, 'unit', sc.unit, 'code', sc.scanned_code, 'at', sc.scanned_at) order by sc.scanned_at), '[]'::jsonb)
       from delivery_item_scans sc left join order_items i on i.id = sc.order_item_id where sc.order_id = o.id),
    'handovers', (select coalesce(jsonb_agg(jsonb_build_object('title', i.product_title, 'method', h.method, 'at', h.handed_at) order by h.handed_at), '[]'::jsonb)
       from delivery_item_handovers h left join order_items i on i.id = h.order_item_id where h.order_id = o.id),
    'signal_events', (select coalesce(jsonb_agg(signal_event_json(e) order by e.detected_at), '[]'::jsonb) from courier_signal_events e where e.order_id = o.id),
    'incidents', (select coalesce(jsonb_agg(jsonb_build_object('kind', x.kind, 'severity', x.severity, 'description', x.description, 'status', x.status, 'at', x.created_at) order by x.created_at), '[]'::jsonb)
       from courier_incidents x where x.order_id = o.id),
    'positions', (select coalesce(jsonb_agg(jsonb_build_object('lat', l.lat, 'lng', l.lng, 'acc', l.accuracy, 'speed', l.speed, 'at', l.recorded_at) order by l.recorded_at), '[]'::jsonb)
       from driver_locations l where l.courier_id = c.id and l.recorded_at between t0 and t1),
    'last_position', (select jsonb_build_object('lat', l.lat, 'lng', l.lng, 'at', l.recorded_at) from driver_locations l where l.courier_id = c.id order by l.recorded_at desc limit 1),
    'period', jsonb_build_object('from', t0, 'to', t1),
    'retention_days', (select retention_days from tracking_settings where id = 1));
  insert into incident_dossiers (order_id, courier_id, reason, data, created_by) values (o.id, c.id, left(_reason, 500), data, auth.uid()) returning id, ref into rid, rref;
  insert into tracking_access_log (admin_id, courier_id, action, reason) values (auth.uid(), c.id, 'incident_dossier', left(concat_ws(' · ', o.order_number, rref, _reason), 300));
  return jsonb_build_object('id', rid, 'ref', rref);
end $$;

create or replace function public.admin_incident_dossier(_id uuid) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare x incident_dossiers;
begin
  perform admin_guard('admin_incident_dossier');
  select * into x from incident_dossiers where id = _id;
  if x.id is null then raise exception 'Dossier introuvable.'; end if;
  insert into tracking_access_log (admin_id, courier_id, action, reason) values (auth.uid(), x.courier_id, 'view_incident_dossier', x.ref);
  return jsonb_build_object('id', x.id, 'ref', x.ref, 'reason', x.reason, 'created_at', x.created_at, 'data', x.data);
end $$;

create or replace function public.admin_incident_dossiers(_order uuid) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
begin
  perform admin_guard('admin_incident_dossiers');
  return (select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'ref', x.ref, 'reason', x.reason, 'created_at', x.created_at,
      'by', (select coalesce(st.full_name, st.email) from admin_staff st where st.user_id = x.created_by)) order by x.created_at desc), '[]'::jsonb)
    from incident_dossiers x where x.order_id = _order);
end $$;

-- droits : fonctions admin réservées à la section « livreurs »
do $$ declare f text; begin
  foreach f in array array['admin_signal_events', 'admin_signal_ack', 'admin_signal_settings', 'admin_courier_security', 'admin_courier_security_status',
                           'admin_incident_dossier_create', 'admin_incident_dossier', 'admin_incident_dossiers'] loop
    insert into admin_fn_sections (fn, sections) values (f, array['livreurs']) on conflict (fn) do update set sections = excluded.sections;
  end loop;
end $$;
revoke all on function public.admin_signal_events(boolean), public.admin_signal_ack(uuid), public.admin_signal_settings(integer),
  public.admin_courier_security(uuid, jsonb), public.admin_courier_security_status(), public.admin_incident_dossier_create(uuid, text),
  public.admin_incident_dossier(uuid), public.admin_incident_dossiers(uuid) from public, anon;
grant execute on function public.admin_signal_events(boolean), public.admin_signal_ack(uuid), public.admin_signal_settings(integer),
  public.admin_courier_security(uuid, jsonb), public.admin_courier_security_status(), public.admin_incident_dossier_create(uuid, text),
  public.admin_incident_dossier(uuid), public.admin_incident_dossiers(uuid) to authenticated;

-- vérification chaque minute
select cron.unschedule('signal-watch') where exists (select 1 from cron.job where jobname = 'signal-watch');
select cron.schedule('signal-watch', '* * * * *', 'select public.signal_watch_tick()');
