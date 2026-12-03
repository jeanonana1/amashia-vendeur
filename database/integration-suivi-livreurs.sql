-- =====================================================================================
-- Suivi GPS des livreurs pendant le service, consenti, transparent et limité.
--   * position acceptée UNIQUEMENT si : consentement actif + livreur en service (en ligne / occupé ou livraison en cours)
--     + hors pause de nuit (heure serveur, fuseau Africa/Douala ; jamais l'heure du téléphone) ;
--   * écriture uniquement par des fonctions serveur (aucune écriture directe dans driver_locations) ;
--   * conservation limitée (30 jours par défaut) puis suppression automatique ; dernière position de chaque livraison
--     gardée avec la livraison à titre de preuve ;
--   * chaque consultation admin d'une position est journalisée.
--   * retard des commandes : compteur depuis l'assignation au livreur, temps de pause de nuit non compté.
-- Loi n° 2024/017 (protection des données à caractère personnel). Ajouts uniquement : aucune donnée supprimée.
-- =====================================================================================

create table if not exists public.tracking_settings (
  id integer primary key default 1 check (id = 1),
  pause_start time not null default '23:00',
  pause_end time not null default '01:00',
  tz text not null default 'Africa/Douala',
  interval_delivery_s integer not null default 30,
  interval_idle_s integer not null default 120,
  retention_days integer not null default 30 check (retention_days between 1 and 365),
  delay_orange_min integer not null default 120,
  delay_red_min integer not null default 240,
  stop_alert_min integer not null default 20,
  zone_radius_km numeric not null default 30,
  route_deviation_km numeric not null default 3,
  updated_at timestamptz not null default now()
);
insert into public.tracking_settings (id) values (1) on conflict do nothing;

create table if not exists public.tracking_policies (
  version integer primary key,
  title text not null,
  body text not null,
  is_current boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists public.driver_tracking_consents (
  id uuid primary key default gen_random_uuid(),
  courier_id uuid not null references public.couriers(id),
  policy_version integer not null references public.tracking_policies(version),
  action text not null check (action in ('accepted', 'withdrawn')),
  at timestamptz not null default clock_timestamp(),
  ip text,
  user_agent text
);
create index if not exists driver_tracking_consents_courier on public.driver_tracking_consents(courier_id, at desc);

create table if not exists public.driver_locations (
  id bigserial primary key,
  courier_id uuid not null references public.couriers(id),
  lat double precision not null,
  lng double precision not null,
  accuracy real,
  speed real,
  heading real,
  recorded_at timestamptz not null,
  received_at timestamptz not null default now(),
  delivery_id uuid,
  order_id uuid,
  source text not null check (source in ('service', 'delivery')),
  client_key text,
  unique (courier_id, client_key)
);
create index if not exists driver_locations_courier_time on public.driver_locations(courier_id, recorded_at desc);
create index if not exists driver_locations_time on public.driver_locations(recorded_at);

create table if not exists public.tracking_access_log (
  id bigserial primary key,
  admin_id uuid,
  courier_id uuid,
  action text not null,       -- view_courier | view_overview | search
  reason text,
  at timestamptz not null default now()
);

-- preuve : dernière position connue de chaque livraison ; alertes de retard déjà envoyées
alter table public.deliveries add column if not exists proof_lat double precision;
alter table public.deliveries add column if not exists proof_lng double precision;
alter table public.deliveries add column if not exists proof_at timestamptz;

do $$
declare t text;
begin
  foreach t in array array['tracking_settings','tracking_policies','driver_tracking_consents','driver_locations','tracking_access_log'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists "admin lecture" on public.%I', t);
    execute format('revoke insert, update, delete on public.%I from anon, authenticated', t);
  end loop;
end $$;
-- positions et journal : lisibles seulement via les fonctions admin (journalisées) ; aucune lecture directe
drop policy if exists "politique publique" on public.tracking_policies;
create policy "politique publique" on public.tracking_policies for select using (true);
create policy "admin lecture" on public.tracking_settings for select using (public.is_admin());
create policy "admin lecture" on public.tracking_access_log for select using (public.is_admin());
-- le livreur voit ses propres consentements
drop policy if exists "livreur : ses consentements" on public.driver_tracking_consents;
create policy "livreur : ses consentements" on public.driver_tracking_consents for select using (courier_id = (select (public.current_courier()).id));

-- ---------------------------------------------------------------- Politique de suivi (version 1, brouillon à faire valider)
insert into public.tracking_policies (version, title, body, is_current) values (1, 'Politique de suivi de position des livreurs Amachia',
$txt$Pourquoi Amachia suit votre position
Pour la sécurité des colis qui vous sont confiés et pour bien coordonner les livraisons (proposer les commandes proches, guider vers le vendeur et le client, retrouver un colis en cas d'incident), Amachia enregistre votre position GPS pendant que vous êtes en service.

Quand votre position est partagée
- Uniquement lorsque vous êtes en service : vous êtes « en ligne » dans l'application, ou vous avez une livraison en cours. Cela peut être à toute heure où vous travaillez.
- Une pause de nuit (par défaut de 23 h 00 à 01 h 00, heure du Cameroun) interrompt totalement le suivi, même si vous êtes en service.
- Aucune position n'est collectée lorsque vous n'êtes pas en service (hors ligne et sans livraison), par exemple chez vous.
- L'application affiche en permanence « Localisation active » ou « Localisation inactive ». Pendant une livraison, Android affiche aussi une notification tant que la localisation est active.

Données collectées
- Position GPS (latitude, longitude), précision, vitesse et direction si le téléphone les fournit, date et heure, et la livraison concernée.

Durée de conservation
- Les positions sont conservées 30 jours, puis supprimées automatiquement.
- La dernière position connue d'une livraison est conservée avec cette livraison, comme preuve, pendant la durée de conservation des commandes.

Qui y a accès
- Uniquement les membres autorisés de l'équipe Amachia, pour la gestion des livraisons ou un incident. Chaque consultation est enregistrée (qui, quand).
- Vos positions ne sont jamais communiquées aux clients ni aux vendeurs, ni vendues.

Vos droits (loi n° 2024/017 relative à la protection des données à caractère personnel)
- Vous pouvez demander à consulter vos données de position, à les faire corriger ou supprimer, en écrivant à Amachia (page Contact ou service livreurs).
- Vous pouvez retirer votre consentement à tout moment depuis l'application (Profil → Ma localisation). Le suivi s'arrête aussitôt. Le suivi étant nécessaire à la sécurité des colis, vous ne pourrez alors plus prendre de livraisons tant que vous n'aurez pas de nouveau donné votre accord.$txt$, true)
on conflict (version) do nothing;

-- ---------------------------------------------------------------- Règles (serveur)
-- la date/heure t tombe-t-elle dans la pause de nuit (fuseau des réglages ; pause pouvant chevaucher minuit) ?
create or replace function public.tracking_in_pause(_t timestamptz default now()) returns boolean
language sql stable security definer set search_path to 'public' as $$
  select case when s.pause_start = s.pause_end then false
              when s.pause_start < s.pause_end then (_t at time zone s.tz)::time >= s.pause_start and (_t at time zone s.tz)::time < s.pause_end
              else (_t at time zone s.tz)::time >= s.pause_start or (_t at time zone s.tz)::time < s.pause_end end
  from tracking_settings s where s.id = 1
$$;

-- minutes de pause de nuit comprises entre a et b (pour ne pas compter la pause dans le retard)
create or replace function public.tracking_pause_minutes(_a timestamptz, _b timestamptz) returns numeric
language plpgsql stable security definer set search_path to 'public' as $$
declare s tracking_settings; d date; ps timestamptz; pe timestamptz; total numeric := 0;
begin
  if _a is null or _b is null or _b <= _a then return 0; end if;
  select * into s from tracking_settings where id = 1;
  if s.pause_start = s.pause_end then return 0; end if;
  for d in select generate_series((_a at time zone s.tz)::date - 1, (_b at time zone s.tz)::date, interval '1 day')::date loop
    ps := (d + s.pause_start) at time zone s.tz;
    pe := (case when s.pause_end > s.pause_start then d else d + 1 end + s.pause_end) at time zone s.tz;
    total := total + greatest(0, extract(epoch from (least(pe, _b) - greatest(ps, _a))) / 60);
  end loop;
  return total;
end $$;

create or replace function public.courier_consent_ok(_courier uuid) returns boolean
language sql stable security definer set search_path to 'public' as $$
  select coalesce((select c.action = 'accepted' and c.policy_version = (select version from tracking_policies where is_current order by version desc limit 1)
                   from driver_tracking_consents c where c.courier_id = _courier order by c.at desc limit 1), false)
$$;

create or replace function public.courier_on_duty(_courier uuid) returns boolean
language sql stable security definer set search_path to 'public' as $$
  select exists (select 1 from couriers c where c.id = _courier and c.status = 'active' and c.availability in ('available', 'busy'))
      or exists (select 1 from deliveries d where d.courier_id = _courier and d.status in ('assigned', 'picked_up', 'in_transit'))
$$;

-- état pour l'application : jamais d'horaire renvoyé, seulement actif / inactif et la fréquence
create or replace function public.courier_tracking_state() returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare c couriers := current_courier(); s tracking_settings; consent boolean; duty boolean; deliv boolean;
begin
  if c.id is null then return jsonb_build_object('active', false); end if;
  select * into s from tracking_settings where id = 1;
  consent := courier_consent_ok(c.id);
  duty := courier_on_duty(c.id);
  deliv := exists (select 1 from deliveries d where d.courier_id = c.id and d.status in ('assigned', 'picked_up', 'in_transit'));
  return jsonb_build_object('active', consent and duty and not tracking_in_pause(now()),
    'consent_required', not consent,
    'policy_version', (select version from tracking_policies where is_current order by version desc limit 1),
    'interval_s', case when deliv then s.interval_delivery_s else s.interval_idle_s end,
    'in_delivery', deliv);
end $$;

create or replace function public.courier_tracking_policy() returns jsonb
language sql stable security definer set search_path to 'public' as $$
  select jsonb_build_object('version', p.version, 'title', p.title, 'body', p.body,
    'consent', (select jsonb_build_object('action', c.action, 'version', c.policy_version, 'at', c.at)
                from driver_tracking_consents c where c.courier_id = (current_courier()).id order by c.at desc limit 1))
  from tracking_policies p where p.is_current order by p.version desc limit 1
$$;

create or replace function public.courier_tracking_consent(_accept boolean, _version integer, _user_agent text default null) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare c couriers := current_courier(); cur int; ip text;
begin
  if c.id is null then raise exception 'Compte livreur introuvable.'; end if;
  select version into cur from tracking_policies where is_current order by version desc limit 1;
  if _accept and _version is distinct from cur then raise exception 'La politique a changé : relisez la nouvelle version.'; end if;
  begin ip := split_part(coalesce(current_setting('request.headers', true)::json->>'x-forwarded-for', ''), ',', 1); exception when others then ip := null; end;
  insert into driver_tracking_consents (courier_id, policy_version, action, ip, user_agent)
  values (c.id, cur, case when _accept then 'accepted' else 'withdrawn' end, nullif(btrim(ip), ''), left(_user_agent, 300));
  -- retrait : le livreur est mis hors ligne (plus de suivi, plus de nouvelles livraisons)
  if not _accept then update couriers set availability = 'offline' where id = c.id; end if;
  return courier_tracking_state();
end $$;

-- réception d'un lot de positions : chaque point est vérifié AVANT enregistrement
create or replace function public.courier_track(_points jsonb) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare c couriers := current_courier(); p jsonb; ok int := 0; rejected int := 0; t timestamptz; d deliveries; last record;
begin
  if c.id is null then raise exception 'Compte livreur non activé.'; end if;
  -- refus global : sans consentement, hors service, ou réception pendant la pause de nuit (heure du serveur)
  if not courier_consent_ok(c.id) or not courier_on_duty(c.id) or tracking_in_pause(now()) then
    return jsonb_build_object('ok', 0, 'rejected', jsonb_array_length(coalesce(_points, '[]'::jsonb)), 'state', courier_tracking_state());
  end if;
  select * into d from deliveries where courier_id = c.id and status in ('assigned', 'picked_up', 'in_transit') order by assigned_at desc nulls last limit 1;
  for p in select * from jsonb_array_elements(coalesce(_points, '[]'::jsonb)) limit 60 loop
    t := least(now(), coalesce((p->>'t')::timestamptz, now()));
    -- point trop ancien (mis en file) : refusé s'il date d'avant 15 min ou s'il tombait dans la pause de nuit
    if t < now() - interval '15 minutes' or tracking_in_pause(t) or (p->>'lat') is null or (p->>'lng') is null
       or abs((p->>'lat')::float8) > 90 or abs((p->>'lng')::float8) > 180 then rejected := rejected + 1; continue; end if;
    insert into driver_locations (courier_id, lat, lng, accuracy, speed, heading, recorded_at, delivery_id, order_id, source, client_key)
    values (c.id, (p->>'lat')::float8, (p->>'lng')::float8, (p->>'acc')::real, (p->>'speed')::real, (p->>'heading')::real, t,
      d.id, d.order_id, case when d.id is null then 'service' else 'delivery' end, left(p->>'k', 64))
    on conflict (courier_id, client_key) do nothing;
    if found then ok := ok + 1; end if;
  end loop;
  select lat, lng, recorded_at into last from driver_locations where courier_id = c.id order by recorded_at desc limit 1;
  if last.lat is not null then
    update couriers set last_lat = last.lat, last_lng = last.lng, last_loc_at = last.recorded_at, last_seen_at = now() where id = c.id;
    if d.id is not null then update deliveries set proof_lat = last.lat, proof_lng = last.lng, proof_at = last.recorded_at where id = d.id; end if;
  end if;
  return jsonb_build_object('ok', ok, 'rejected', rejected, 'state', courier_tracking_state());
end $$;

-- l'ancien envoi de position (propositions de commandes proches) obéit désormais aux mêmes règles
create or replace function public.courier_ping(_lat double precision, _lng double precision) returns void
language plpgsql security definer set search_path to 'public' as $$
declare c couriers := current_courier();
begin
  if _lat is null or _lng is null or c.id is null then return; end if;
  update couriers set last_seen_at = now() where id = c.id;
  if not courier_consent_ok(c.id) or not courier_on_duty(c.id) or tracking_in_pause(now()) then return; end if;
  update couriers set last_lat = _lat, last_lng = _lng, last_loc_at = now() where id = c.id;
end $$;

-- sans consentement : impossible de se mettre en ligne ou de prendre une livraison
create or replace function public.courier_set_availability(_availability text) returns void
language plpgsql security definer set search_path to 'public' as $$
declare c couriers := current_courier();
begin
  if c.id is null then raise exception 'Compte livreur non activé.'; end if;
  if _availability not in ('available', 'offline', 'busy') then raise exception 'Disponibilité inconnue.'; end if;
  if _availability <> 'offline' and not courier_consent_ok(c.id) then
    raise exception 'Acceptez la politique de localisation (Profil → Ma localisation) pour vous mettre en ligne.';
  end if;
  update couriers set availability = _availability, last_seen_at = now() where id = c.id;
end $$;

-- ---------------------------------------------------------------- Retard des commandes
create or replace function public.delivery_delay(_assigned timestamptz, _done timestamptz default null) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare s tracking_settings; m numeric;
begin
  if _assigned is null then return null; end if;
  select * into s from tracking_settings where id = 1;
  m := greatest(0, extract(epoch from (coalesce(_done, now()) - _assigned)) / 60 - tracking_pause_minutes(_assigned, coalesce(_done, now())));
  return jsonb_build_object('minutes', round(m),
    'level', case when m >= s.delay_red_min then 'red' when m >= s.delay_orange_min then 'orange' else 'green' end,
    'label', case when m >= s.delay_red_min then 'En retard' when m >= s.delay_orange_min then 'À livrer rapidement' else 'À l''heure' end);
end $$;

-- ---------------------------------------------------------------- Admin
create or replace function public.admin_tracking_search(_q text) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
begin
  perform admin_guard('admin_tracking_search');
  return (select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'name', c.full_name, 'code', c.courier_code, 'phone', c.phone, 'city', c.city,
      'on_duty', courier_on_duty(c.id)) order by c.full_name), '[]'::jsonb)
    from couriers c
    where coalesce(btrim(_q), '') = '' or c.full_name ilike '%' || _q || '%' or c.courier_code ilike '%' || _q || '%'
       or regexp_replace(coalesce(c.phone, ''), '\D', '', 'g') like '%' || regexp_replace(_q, '\D', '', 'g') || '%' and length(regexp_replace(_q, '\D', '', 'g')) >= 3
    limit 20);
end $$;


-- distance (km) d'un point au segment A→B (approximation plane, suffisante à l'échelle d'une ville)
create or replace function public.km_to_segment(_lat float8, _lng float8, _alat float8, _alng float8, _blat float8, _blng float8) returns numeric
language sql immutable as $$
  with k as (select 111.32 * cos(radians(_alat)) kx, 110.57 ky),
  v as (select (_blng - _alng) * kx bx, (_blat - _alat) * ky by_, (_lng - _alng) * kx px, (_lat - _alat) * ky py from k),
  t as (select greatest(0, least(1, case when bx * bx + by_ * by_ = 0 then 0 else (px * bx + py * by_) / (bx * bx + by_ * by_) end)) t, bx, by_, px, py from v)
  select round(sqrt(power(px - t * bx, 2) + power(py - t * by_, 2))::numeric, 1) from t
$$;

-- fiche de suivi d'un livreur (consultation journalisée)
create or replace function public.admin_tracking_courier(_courier uuid, _reason text default null) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare c couriers; s tracking_settings; duty boolean; pause boolean; d deliveries; o orders; live boolean; pk jsonb; stop_min numeric; lastp record;
begin
  perform admin_guard('admin_tracking_courier');
  select * into c from couriers where id = _courier;
  if c.id is null then raise exception 'Livreur introuvable.'; end if;
  insert into tracking_access_log (admin_id, courier_id, action, reason) values (auth.uid(), c.id, 'view_courier', left(_reason, 300));
  select * into s from tracking_settings where id = 1;
  duty := courier_on_duty(c.id); pause := tracking_in_pause(now());
  live := duty and not pause and courier_consent_ok(c.id);
  select * into d from deliveries where courier_id = c.id and status in ('assigned', 'picked_up', 'in_transit') order by assigned_at desc nulls last limit 1;
  if d.id is not null then select * into o from orders where id = d.order_id; pk := order_pickup(o.id); end if;
  select lat, lng, recorded_at into lastp from driver_locations where courier_id = c.id order by recorded_at desc limit 1;
  -- arrêt anormalement long : toutes les positions des N dernières minutes à moins de 150 m de la dernière
  if live and d.id is not null and lastp.lat is not null then
    select extract(epoch from (max(recorded_at) - min(recorded_at))) / 60 into stop_min from driver_locations
     where courier_id = c.id and recorded_at > now() - make_interval(mins => s.stop_alert_min * 2)
       and km_between(lat, lng, lastp.lat, lastp.lng) < 0.15;
  end if;
  return jsonb_build_object(
    'courier', jsonb_build_object('id', c.id, 'name', c.full_name, 'code', c.courier_code, 'phone', c.phone, 'city', c.city, 'vehicle', c.vehicle_type, 'availability', c.availability),
    'on_duty', duty, 'live', live, 'consent', courier_consent_ok(c.id),
    'status_text', case when live then 'En service' when duty and pause then 'Localisation suspendue (pause de nuit)' when duty then 'En service, localisation non partagée' else 'Hors service' end,
    'position', case when live then jsonb_build_object('lat', c.last_lat, 'lng', c.last_lng, 'at', c.last_loc_at) end,
    'last_known', case when not live and lastp.lat is not null then jsonb_build_object('lat', lastp.lat, 'lng', lastp.lng, 'at', lastp.recorded_at) end,
    'track', (select coalesce(jsonb_agg(jsonb_build_array(lng, lat) order by recorded_at), '[]'::jsonb) from driver_locations
              where courier_id = c.id and recorded_at > date_trunc('day', now() at time zone s.tz) at time zone s.tz),
    'delivery', case when d.id is null then null else jsonb_build_object('order_number', o.order_number, 'status', d.status, 'customer', o.full_name,
        'phone', o.contact_phone, 'address', concat_ws(', ', nullif(o.district, ''), o.city), 'details', o.address_details,
        'pickup', pk, 'assigned_at', d.assigned_at, 'delay', delivery_delay(d.assigned_at)) end,
    'alerts', (select coalesce(jsonb_agg(a), '[]'::jsonb) from (
        select jsonb_build_object('kind', 'stop', 'text', format('Arrêt prolongé : immobile depuis environ %s min pendant une livraison', round(stop_min))) a where stop_min >= s.stop_alert_min
        union all
        select jsonb_build_object('kind', 'zone', 'text', format('Hors zone : à %s km du point de ramassage', km_between(lastp.lat, lastp.lng, (pk->>'lat')::float8, (pk->>'lng')::float8)))
          where live and pk is not null and pk->>'lat' is not null and lastp.lat is not null
            and km_between(lastp.lat, lastp.lng, (pk->>'lat')::float8, (pk->>'lng')::float8) > s.zone_radius_km
        union all
        select jsonb_build_object('kind', 'route', 'text', format('Écart d''itinéraire : à %s km du trajet ramassage → client', x.km))
          from (select km_to_segment(lastp.lat, lastp.lng, (pk->>'lat')::float8, (pk->>'lng')::float8, g[1]::float8, g[2]::float8) km
                from (select regexp_match(coalesce(o.address_details, ''), 'GPS:\s*(-?[\d.]+),\s*(-?[\d.]+)') g) gg where g is not null) x
          where live and pk is not null and pk->>'lat' is not null and lastp.lat is not null and x.km > s.route_deviation_km
        union all
        select jsonb_build_object('kind', 'delay', 'text', format('Commande %s : %s', o.order_number, delivery_delay(d.assigned_at)->>'label'))
          where d.id is not null and delivery_delay(d.assigned_at)->>'level' <> 'green') q));
end $$;

-- vue d'ensemble : livreurs en service (positions en direct seulement hors pause) + livraisons en cours avec retard
create or replace function public.admin_tracking_overview(_delay text default null) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare pause boolean := tracking_in_pause(now());
begin
  perform admin_guard('admin_tracking_overview');
  insert into tracking_access_log (admin_id, action) values (auth.uid(), 'view_overview');
  return jsonb_build_object('pause', pause,
    'couriers', (select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'name', c.full_name, 'code', c.courier_code, 'phone', c.phone,
        'lat', case when not pause and courier_consent_ok(c.id) then c.last_lat end, 'lng', case when not pause and courier_consent_ok(c.id) then c.last_lng end,
        'at', c.last_loc_at,
        'deliveries', (select count(*) from deliveries d where d.courier_id = c.id and d.status in ('assigned', 'picked_up', 'in_transit')),
        'worst', (select max(case delivery_delay(d.assigned_at)->>'level' when 'red' then 3 when 'orange' then 2 else 1 end) from deliveries d where d.courier_id = c.id and d.status in ('assigned', 'picked_up', 'in_transit')))), '[]'::jsonb)
      from couriers c where courier_on_duty(c.id)),
    'deliveries', (select coalesce(jsonb_agg(x order by (x->'delay'->>'minutes')::int desc), '[]'::jsonb) from (
      select jsonb_build_object('order_number', o.order_number, 'status', d.status, 'courier', c.full_name, 'courier_id', c.id, 'courier_phone', c.phone,
        'address', concat_ws(', ', nullif(o.district, ''), o.city), 'delay', delivery_delay(d.assigned_at)) x
      from deliveries d join orders o on o.id = d.order_id join couriers c on c.id = d.courier_id
      where d.status in ('assigned', 'picked_up', 'in_transit')
        and (_delay is null or delivery_delay(d.assigned_at)->>'level' = _delay)) q),
    'counts', (select jsonb_build_object('green', count(*) filter (where l = 'green'), 'orange', count(*) filter (where l = 'orange'), 'red', count(*) filter (where l = 'red'))
      from (select delivery_delay(d.assigned_at)->>'level' l from deliveries d where d.status in ('assigned', 'picked_up', 'in_transit')) q));
end $$;

create or replace function public.admin_tracking_settings(_s jsonb default null) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
begin
  perform admin_guard('admin_tracking_settings');
  if _s is not null then
    update tracking_settings set
      pause_start = coalesce((_s->>'pause_start')::time, pause_start), pause_end = coalesce((_s->>'pause_end')::time, pause_end),
      interval_delivery_s = least(600, greatest(10, coalesce((_s->>'interval_delivery_s')::int, interval_delivery_s))),
      interval_idle_s = least(1800, greatest(30, coalesce((_s->>'interval_idle_s')::int, interval_idle_s))),
      retention_days = least(365, greatest(1, coalesce((_s->>'retention_days')::int, retention_days))),
      delay_orange_min = greatest(1, coalesce((_s->>'delay_orange_min')::int, delay_orange_min)),
      delay_red_min = greatest(2, coalesce((_s->>'delay_red_min')::int, delay_red_min)),
      stop_alert_min = greatest(1, coalesce((_s->>'stop_alert_min')::int, stop_alert_min)),
      zone_radius_km = greatest(1, coalesce((_s->>'zone_radius_km')::numeric, zone_radius_km)),
      route_deviation_km = greatest(0.5, coalesce((_s->>'route_deviation_km')::numeric, route_deviation_km)),
      updated_at = now() where id = 1;
  end if;
  return jsonb_build_object('settings', (select to_jsonb(s) from tracking_settings s where id = 1),
    'policy', (select to_jsonb(p) from tracking_policies p where is_current order by version desc limit 1),
    'consents', (select coalesce(jsonb_agg(x), '[]'::jsonb) from (select jsonb_build_object('courier', c.full_name, 'code', c.courier_code,
        'action', l.action, 'version', l.policy_version, 'at', l.at) x
      from couriers c left join lateral (select * from driver_tracking_consents k where k.courier_id = c.id order by k.at desc limit 1) l on true order by c.full_name) q),
    'access_log', (select coalesce(jsonb_agg(jsonb_build_object('at', a.at, 'action', a.action, 'courier', c.full_name, 'admin', coalesce(st.full_name, st.email, a.admin_id::text), 'reason', a.reason) order by a.at desc), '[]'::jsonb)
      from (select * from tracking_access_log order by at desc limit 100) a left join couriers c on c.id = a.courier_id left join admin_staff st on st.user_id = a.admin_id));
end $$;

-- nouvelle version de la politique : tous les livreurs doivent l'accepter de nouveau
create or replace function public.admin_publish_tracking_policy(_title text, _body text) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare v int;
begin
  perform admin_guard('admin_publish_tracking_policy');
  if length(coalesce(btrim(_body), '')) < 100 then raise exception 'Texte trop court.'; end if;
  select coalesce(max(version), 0) + 1 into v from tracking_policies;
  update tracking_policies set is_current = false where is_current;
  insert into tracking_policies (version, title, body, is_current) values (v, coalesce(nullif(btrim(_title), ''), 'Politique de suivi de position des livreurs Amachia'), _body, true);
  return admin_tracking_settings(null);
end $$;

insert into public.admin_fn_sections (fn, sections) values
  ('admin_tracking_search', array['livreurs']), ('admin_tracking_courier', array['livreurs']), ('admin_tracking_overview', array['livreurs']),
  ('admin_tracking_settings', array['livreurs']), ('admin_publish_tracking_policy', array['livreurs'])
on conflict (fn) do update set sections = excluded.sections;

-- ---------------------------------------------------------------- Conservation limitée
create or replace function public.tracking_purge() returns integer
language plpgsql security definer set search_path to 'public' as $$
declare n int;
begin
  delete from driver_locations where recorded_at < now() - make_interval(days => (select retention_days from tracking_settings where id = 1));
  get diagnostics n = row_count;
  delete from tracking_access_log where at < now() - interval '2 years';
  return n;
end $$;
do $$ begin
  perform cron.unschedule('tracking-purge') where exists (select 1 from cron.job where jobname = 'tracking-purge');
  perform cron.schedule('tracking-purge', '23 3 * * *', 'select public.tracking_purge()');
end $$;

-- ---------------------------------------------------------------- Droits
do $$
declare f text;
begin
  foreach f in array array['tracking_in_pause(timestamptz)','tracking_pause_minutes(timestamptz,timestamptz)','courier_consent_ok(uuid)','courier_on_duty(uuid)','tracking_purge()'] loop
    execute format('revoke all on function public.%s from public, anon, authenticated', f);
  end loop;
  foreach f in array array['courier_tracking_state()','courier_tracking_policy()','courier_tracking_consent(boolean,integer,text)','courier_track(jsonb)',
    'delivery_delay(timestamptz,timestamptz)','admin_tracking_search(text)','admin_tracking_courier(uuid,text)','admin_tracking_overview(text)',
    'admin_tracking_settings(jsonb)','admin_publish_tracking_policy(text,text)'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
