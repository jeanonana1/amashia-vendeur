-- =====================================================================
-- Amachia Prime — Sécurité, étapes B + C
-- Réputation des livreurs (notes de l'expéditeur Prime et du client Amachia),
-- score 0-100, niveaux et plafond de valeur vérifié par le serveur à l'attribution ;
-- mode de maturité par ville (Lancement / Croissance / Maturité) et plafond global,
-- tout paramétrable par l'administration. Colis au-dessus du plafond global :
-- validation manuelle de l'administration (au lieu d'un refus). Migration ADDITIVE.
-- =====================================================================

-- 1) Réglages (une seule ligne, modifiable par l'admin)
create table if not exists public.security_settings (
  id int primary key default 1 check (id = 1),
  global_cap integer not null default 75000,
  launch_max integer not null default 15,      -- moins de 15 livreurs actifs dans la ville : Lancement
  growth_max integer not null default 60,      -- 15 à 60 : Croissance ; au-delà : Maturité
  min_ratings integer not null default 5,      -- notes minimum avant de débloquer un niveau supérieur au premier
  launch_course_factor numeric not null default 0.4,
  growth_course_factor numeric not null default 0.7,
  growth_cap_factor numeric not null default 2,
  levels jsonb not null default '[
    {"level":1,"name":"Débutant","courses":0,"note":0,"success":0,"cap":15000},
    {"level":2,"name":"Confirmé","courses":20,"note":4.0,"success":0.90,"cap":50000},
    {"level":3,"name":"Confiance","courses":60,"note":4.3,"success":0.95,"cap":150000},
    {"level":4,"name":"Élite","courses":150,"note":4.6,"success":0.97,"cap":500000,"no_incident_days":90},
    {"level":5,"name":"Partenaire","courses":400,"note":4.8,"success":0.98,"cap":null}
  ]'::jsonb,
  updated_at timestamptz not null default now(),
  updated_by uuid
);
insert into public.security_settings (id) values (1) on conflict (id) do nothing;
alter table public.security_settings enable row level security;
revoke all on public.security_settings from anon, authenticated;

-- mode forcé par ville (sinon calculé selon le nombre de livreurs actifs)
create table if not exists public.security_city_modes (
  city text primary key,
  mode text check (mode in ('lancement', 'croissance', 'maturite')),
  updated_at timestamptz not null default now()
);
alter table public.security_city_modes enable row level security;
revoke all on public.security_city_modes from anon, authenticated;

-- 2) Notes des livreurs (une note = une course terminée, non modifiable)
create table if not exists public.driver_ratings (
  id bigint generated always as identity primary key,
  courier_id uuid not null,
  source text not null check (source in ('prime', 'marketplace')),
  request_id uuid, order_id uuid,
  rater_user uuid not null,
  stars smallint not null check (stars between 1 and 5),
  punctuality smallint check (punctuality between 1 and 5),
  behavior smallint check (behavior between 1 and 5),
  parcel_state smallint check (parcel_state between 1 and 5),
  comment text,
  created_at timestamptz not null default now()
);
create unique index if not exists driver_ratings_request_uq on public.driver_ratings (request_id) where request_id is not null;
create unique index if not exists driver_ratings_order_uq on public.driver_ratings (order_id) where order_id is not null;
create index if not exists driver_ratings_courier_idx on public.driver_ratings (courier_id, created_at desc);
alter table public.driver_ratings enable row level security;
revoke all on public.driver_ratings from anon, authenticated;
drop trigger if exists driver_ratings_no_change on public.driver_ratings;
create trigger driver_ratings_no_change before update or delete on public.driver_ratings for each row execute function public.handover_append_only();

-- valeur déclarée des envois Prime + validation manuelle des colis de valeur
alter table public.delivery_requests add column if not exists declared_value integer,
  add column if not exists value_review boolean not null default false,
  add column if not exists value_approved_at timestamptz, add column if not exists value_approved_by uuid;
alter table public.orders add column if not exists value_approved_at timestamptz, add column if not exists value_approved_by uuid;

-- 3) Mode de maturité d'une ville
create or replace function public.security_city_mode(_city text) returns text language sql stable security definer set search_path = public as $$
  select coalesce((select m.mode from security_city_modes m where lower(m.city) = lower(coalesce(_city, '')) and m.mode is not null),
    case when n < s.launch_max then 'lancement' when n <= s.growth_max then 'croissance' else 'maturite' end)
  from security_settings s,
  lateral (select count(*) n from couriers c where public.courier_ready(c) and not coalesce(c.company_disabled, false)
           and lower(coalesce(c.city, '')) = lower(coalesce(_city, ''))) x
  where s.id = 1
$$;

-- 4) Réputation : 50 dernières courses (Prime + marketplace), notes, réussite, ponctualité, incidents
create or replace function public.courier_reputation(_courier uuid) returns jsonb language plpgsql stable security definer set search_path = public as $$
declare c couriers; s security_settings; mode text; ok int := 0; ko int := 0; done_total int; avg_note numeric; n_notes int; punct numeric;
  incidents int; score numeric; lv jsonb; best jsonb; cf numeric; cap int; x jsonb;
begin
  select * into c from couriers where id = _courier;
  if c.id is null then return null; end if;
  select * into s from security_settings where id = 1;
  -- 50 dernières courses terminées (livrées ou en échec)
  with last50 as (
    (select (d.status = 'delivered') good, coalesce(d.delivered_at, d.failed_at, d.updated_at) at from deliveries d where d.courier_id = c.id and d.status in ('delivered', 'failed'))
    union all
    (select (r.status = 'livre') good, coalesce(r.delivered_at, r.cancelled_at) at from delivery_requests r
       where r.courier_id = c.id and (r.status = 'livre' or (r.status = 'annule' and r.accepted_at is not null and r.cancelled_by is distinct from 'expediteur')))
    order by at desc nulls last limit 50)
  select count(*) filter (where good), count(*) filter (where not good) into ok, ko from last50;
  done_total := (select count(*) from deliveries where courier_id = c.id and status = 'delivered') + (select count(*) from delivery_requests where courier_id = c.id and status = 'livre');
  select avg(stars), count(*), avg(punctuality) into avg_note, n_notes, punct from (select stars, punctuality from driver_ratings where courier_id = c.id order by created_at desc limit 50) t;
  incidents := (select count(*) from courier_incidents i where i.courier_id = c.id and i.created_at > now() - interval '90 days' and i.status in ('confirme', 'fonde', 'confirmed'));
  score := 55 * (coalesce(avg_note, 4.0) / 5) + 30 * (case when ok + ko = 0 then 1 else ok::numeric / (ok + ko) end) + 15 * (coalesce(punct, 4.5) / 5) - 15 * incidents;
  score := greatest(0, least(100, round(score)));
  mode := public.security_city_mode(c.city);
  cf := case mode when 'lancement' then s.launch_course_factor when 'croissance' then s.growth_course_factor else 1 end;
  -- niveau le plus élevé dont toutes les conditions sont réunies
  best := s.levels->0;
  for x in select * from jsonb_array_elements(s.levels) loop
    if (x->>'level')::int = 1 then continue; end if;
    exit when done_total < ceil((x->>'courses')::numeric * cf)
      or coalesce(n_notes, 0) < s.min_ratings
      or coalesce(avg_note, 0) < (x->>'note')::numeric
      or (case when ok + ko = 0 then 0 else ok::numeric / (ok + ko) end) < (x->>'success')::numeric
      or (x ? 'no_incident_days' and incidents > 0);
    best := x;
  end loop;
  -- plafond : selon le niveau et le mode de la ville, jamais au-delà du plafond global
  cap := nullif(best->>'cap', '')::int;
  if mode = 'lancement' then cap := s.global_cap;
  elsif mode = 'croissance' then cap := least(coalesce(round(cap * s.growth_cap_factor)::int, s.global_cap), s.global_cap);
  else cap := least(coalesce(cap, s.global_cap), s.global_cap); end if;
  return jsonb_build_object('score', score, 'level', (best->>'level')::int, 'level_name', best->>'name', 'cap', cap, 'mode', mode,
    'global_cap', s.global_cap, 'courses', done_total, 'recent_ok', ok, 'recent_failed', ko,
    'success_rate', case when ok + ko = 0 then null else round(ok::numeric / (ok + ko), 3) end,
    'avg_note', round(avg_note, 2), 'ratings', coalesce(n_notes, 0), 'punctuality', round(punct, 2), 'incidents_90d', incidents);
end $$;
revoke all on function public.courier_reputation(uuid) from public, anon;
grant execute on function public.courier_reputation(uuid) to authenticated;

create or replace function public.courier_cap(_courier uuid) returns integer language sql stable security definer set search_path = public as $$
  select (public.courier_reputation(_courier)->>'cap')::int
$$;

-- 5) Notes : expéditeur Prime / client Amachia (course terminée seulement, une fois)
create or replace function public.net_rate_courier(_code text, _stars int, _punctuality int default null, _behavior int default null, _parcel int default null, _comment text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r delivery_requests;
begin
  select * into r from delivery_requests where tracking_code = upper(btrim(coalesce(_code, ''))) and sender_user_id = auth.uid();
  if r.id is null then raise exception 'Envoi introuvable.'; end if;
  if r.status <> 'livre' or r.courier_id is null then raise exception 'Vous pourrez noter le livreur une fois le colis livré.'; end if;
  if r.delivered_at < now() - interval '30 days' then raise exception 'Le délai pour noter cette course est dépassé.'; end if;
  if exists (select 1 from driver_ratings where request_id = r.id) then raise exception 'Vous avez déjà noté cette course.'; end if;
  -- anti-collusion : on ne note pas son propre compte
  if exists (select 1 from couriers c where c.id = r.courier_id and c.user_id = auth.uid()) then raise exception 'Vous ne pouvez pas vous noter vous-même.'; end if;
  insert into driver_ratings (courier_id, source, request_id, rater_user, stars, punctuality, behavior, parcel_state, comment)
  values (r.courier_id, 'prime', r.id, auth.uid(), _stars, _punctuality, _behavior, _parcel, nullif(left(btrim(coalesce(_comment, '')), 500), ''));
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.customer_rate_courier(_order uuid, _stars int, _punctuality int default null, _behavior int default null, _parcel int default null, _comment text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare o orders; d deliveries;
begin
  select * into o from orders where id = _order and user_id = auth.uid();
  if o.id is null then raise exception 'Commande introuvable.'; end if;
  select * into d from deliveries where order_id = o.id and status = 'delivered';
  if d.id is null or d.courier_id is null then raise exception 'Vous pourrez noter le livreur une fois la commande livrée.'; end if;
  if d.delivered_at < now() - interval '30 days' then raise exception 'Le délai pour noter cette livraison est dépassé.'; end if;
  if exists (select 1 from driver_ratings where order_id = o.id) then raise exception 'Vous avez déjà noté cette livraison.'; end if;
  if exists (select 1 from couriers c where c.id = d.courier_id and c.user_id = auth.uid()) then raise exception 'Vous ne pouvez pas vous noter vous-même.'; end if;
  insert into driver_ratings (courier_id, source, order_id, rater_user, stars, punctuality, behavior, parcel_state, comment)
  values (d.courier_id, 'marketplace', o.id, auth.uid(), _stars, _punctuality, _behavior, _parcel, nullif(left(btrim(coalesce(_comment, '')), 500), ''));
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.customer_courier_rating(_order uuid) returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('can_rate', d.id is not null and not exists (select 1 from driver_ratings x where x.order_id = o.id) and d.delivered_at > now() - interval '30 days',
    'rated', exists (select 1 from driver_ratings x where x.order_id = o.id),
    'courier', (select split_part(c.full_name, ' ', 1) from couriers c where c.id = d.courier_id),
    'photo', (select c.photo_url from couriers c where c.id = d.courier_id))
  from orders o left join deliveries d on d.order_id = o.id and d.status = 'delivered'
  where o.id = _order and o.user_id = auth.uid()
$$;

grant execute on function public.net_rate_courier(text, int, int, int, int, text), public.customer_rate_courier(uuid, int, int, int, int, text), public.customer_courier_rating(uuid) to authenticated;
revoke execute on function public.net_rate_courier(text, int, int, int, int, text), public.customer_rate_courier(uuid, int, int, int, int, text), public.customer_courier_rating(uuid) from anon;

-- 6) Le livreur voit sa réputation
create or replace function public.courier_my_reputation() returns jsonb language plpgsql stable security definer set search_path = public as $$
declare c couriers := coalesce(public.current_courier(), public.net_courier_self());
begin
  if c.id is null then return null; end if;
  return public.courier_reputation(c.id) || jsonb_build_object('levels', (select levels from security_settings where id = 1));
end $$;
grant execute on function public.courier_my_reputation() to authenticated;

-- 7) Administration : réglages, modes des villes, validation des colis de valeur
create or replace function public.admin_security_settings() returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_security_settings');
  return (select to_jsonb(s) from security_settings s where id = 1) || jsonb_build_object(
    'cities', coalesce((select jsonb_agg(jsonb_build_object('city', x.city, 'active', x.n, 'mode', public.security_city_mode(x.city), 'forced', m.mode) order by x.n desc)
      from (select coalesce(c.city, '—') city, count(*) filter (where public.courier_ready(c)) n from couriers c group by 1) x
      left join security_city_modes m on lower(m.city) = lower(x.city)), '[]'::jsonb));
end $$;

create or replace function public.admin_save_security_settings(_p jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_save_security_settings');
  update security_settings set
    global_cap = greatest(1000, coalesce((_p->>'global_cap')::int, global_cap)),
    launch_max = greatest(1, coalesce((_p->>'launch_max')::int, launch_max)),
    growth_max = greatest(2, coalesce((_p->>'growth_max')::int, growth_max)),
    min_ratings = greatest(0, coalesce((_p->>'min_ratings')::int, min_ratings)),
    launch_course_factor = least(1, greatest(0.05, coalesce((_p->>'launch_course_factor')::numeric, launch_course_factor))),
    growth_course_factor = least(1, greatest(0.05, coalesce((_p->>'growth_course_factor')::numeric, growth_course_factor))),
    growth_cap_factor = least(10, greatest(1, coalesce((_p->>'growth_cap_factor')::numeric, growth_cap_factor))),
    levels = case when jsonb_typeof(_p->'levels') = 'array' and jsonb_array_length(_p->'levels') = 5 then _p->'levels' else levels end,
    updated_at = now(), updated_by = auth.uid()
  where id = 1;
  perform public.net_log('security_settings_update', 'settings', null, left((_p - 'levels')::text, 300));
  return public.admin_security_settings();
end $$;

create or replace function public.admin_set_city_mode(_city text, _mode text) returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_set_city_mode');
  if _mode is not null and _mode not in ('lancement', 'croissance', 'maturite') then raise exception 'Mode invalide.'; end if;
  insert into security_city_modes (city, mode) values (btrim(_city), _mode) on conflict (city) do update set mode = excluded.mode, updated_at = now();
  perform public.net_log('security_city_mode', 'settings', null, btrim(_city) || ' → ' || coalesce(_mode, 'auto'));
  return public.admin_security_settings();
end $$;

-- colis au-dessus du plafond global en attente de validation
create or replace function public.admin_value_reviews() returns jsonb language plpgsql security definer set search_path = public as $$
declare g int := (select global_cap from security_settings where id = 1);
begin
  perform public.admin_guard('admin_value_reviews');
  return jsonb_build_object('global_cap', g,
    'prime', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'tracking_code', r.tracking_code, 'value', r.declared_value, 'created_at', r.created_at,
        'sender', r.sender_name, 'description', r.parcel_description, 'city', (select city from cm_districts where id = r.pickup_district_id)) order by r.created_at)
      from delivery_requests r where r.value_review and r.value_approved_at is null and r.status = 'en_attente'), '[]'::jsonb),
    'marketplace', coalesce((select jsonb_agg(jsonb_build_object('id', o.id, 'order_number', o.order_number, 'value', o.total_fcfa, 'created_at', o.created_at, 'city', o.city) order by o.created_at)
      from orders o where o.total_fcfa > g and o.value_approved_at is null and o.status not in ('Annulée', 'Livrée')
        and (not o.cc_needs_confirm or o.cc_confirmed_at is not null)
        and not exists (select 1 from deliveries d where d.order_id = o.id and d.status in ('assigned', 'picked_up', 'in_transit', 'delivered'))), '[]'::jsonb));
end $$;

create or replace function public.admin_approve_value(_kind text, _id uuid) returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_approve_value');
  if _kind = 'prime' then
    update delivery_requests set value_approved_at = now(), value_approved_by = auth.uid(), updated_at = now() where id = _id and value_review;
    if not found then raise exception 'Envoi introuvable.'; end if;
    perform public.net_req_event(_id, 'en_attente', 'Colis de valeur validé par Amachia Prime : recherche du livreur');
    perform public.net_request_assign(_id);
  elsif _kind = 'marketplace' then
    update orders set value_approved_at = now(), value_approved_by = auth.uid() where id = _id;
    if not found then raise exception 'Commande introuvable.'; end if;
    -- la commande repart vers les livreurs
    if not exists (select 1 from courier_feed f where f.order_id = _id and f.kind = 'new_order' and f.created_at > now() - interval '2 minutes') then
      insert into courier_feed (kind, order_id, city) select 'new_order', o.id, order_courier_city(o) from orders o where o.id = _id;
    end if;
  else raise exception 'Type invalide.'; end if;
  perform public.net_log('value_approved', _kind, _id);
  return public.admin_value_reviews();
end $$;

create or replace function public.admin_courier_reputation(_courier uuid) returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_courier_reputation');
  return public.courier_reputation(_courier) || jsonb_build_object('last_ratings', coalesce((select jsonb_agg(jsonb_build_object('stars', stars, 'source', source, 'comment', comment, 'at', created_at) order by created_at desc)
    from (select * from driver_ratings where courier_id = _courier order by created_at desc limit 20) t), '[]'::jsonb));
end $$;

insert into admin_fn_sections (fn, sections) values
  ('admin_security_settings', array['livreurs']), ('admin_save_security_settings', array['livreurs']), ('admin_set_city_mode', array['livreurs']),
  ('admin_value_reviews', array['livreurs']), ('admin_approve_value', array['livreurs']), ('admin_courier_reputation', array['livreurs'])
on conflict (fn) do update set sections = excluded.sections;
grant execute on function public.admin_security_settings(), public.admin_save_security_settings(jsonb), public.admin_set_city_mode(text, text),
  public.admin_value_reviews(), public.admin_approve_value(text, uuid), public.admin_courier_reputation(uuid) to authenticated;
revoke execute on function public.admin_security_settings(), public.admin_save_security_settings(jsonb), public.admin_set_city_mode(text, text),
  public.admin_value_reviews(), public.admin_approve_value(text, uuid), public.admin_courier_reputation(uuid) from anon;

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
  -- valeur de la commande : plafond global de la plateforme et plafond du livreur (sauf validation manuelle de l'admin)
  if o.value_approved_at is null and coalesce(o.total_fcfa, 0) > (select global_cap from security_settings where id = 1) then return null; end if;
  if o.value_approved_at is null and coalesce(o.total_fcfa, 0) > coalesce(public.courier_cap(c.id), 0) then return null; end if;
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
CREATE OR REPLACE FUNCTION public.net_request_create(_p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare uid uuid := auth.uid(); sp text := public.net_phone9(_p->>'sender_phone'); rp text := public.net_phone9(_p->>'recipient_phone');
  pk cm_districts; dp cm_districts; sz text := coalesce(_p->>'parcel_size', 'petit'); sched timestamptz; code text; rid uuid; o record; tar uuid := nullif(_p->>'tariff_id', '')::uuid;
begin
  if uid is null then raise exception 'Confirmez d''abord votre adresse e-mail.'; end if;
  perform public.net_throttle('request_create', 10, interval '1 hour');
  if coalesce((_p->>'consent')::boolean, false) is not true then raise exception 'Vous devez accepter le traitement des données de l''envoi.'; end if;
  if length(btrim(coalesce(_p->>'sender_name', ''))) < 2 then raise exception 'Indiquez votre nom.'; end if;
  if sp !~ '^6\d{8}$' then raise exception 'Votre numéro de téléphone est invalide (9 chiffres, commence par 6).'; end if;
  if length(btrim(coalesce(_p->>'recipient_name', ''))) < 2 then raise exception 'Indiquez le nom du destinataire.'; end if;
  if rp !~ '^6\d{8}$' then raise exception 'Le numéro du destinataire est invalide (9 chiffres, commence par 6).'; end if;
  select * into pk from cm_districts where id = (_p->>'pickup_district_id')::bigint and is_active;
  select * into dp from cm_districts where id = (_p->>'dropoff_district_id')::bigint and is_active;
  if pk.id is null or dp.id is null then raise exception 'Choisissez les quartiers d''enlèvement et de livraison dans la liste.'; end if;
  if lower(pk.city) <> lower(dp.city) then raise exception 'L''enlèvement et la livraison doivent être dans la même ville.'; end if;
  -- position GPS partagée : le repère de l'enlèvement devient facultatif
  if nullif(_p->>'pickup_lat', '') is not null and length(btrim(coalesce(_p->>'pickup_address', ''))) < 3 then
    _p := _p || jsonb_build_object('pickup_address', 'Position GPS partagée par l''expéditeur');
  end if;
  if nullif(_p->>'parcel_photo', '') is not null and (_p->>'parcel_photo') not like uid::text || '/%' then raise exception 'Photo du colis invalide : renvoyez-la.'; end if;
  if length(btrim(coalesce(_p->>'pickup_address', ''))) < 3 or length(btrim(coalesce(_p->>'dropoff_address', ''))) < 3 then raise exception 'Précisez les adresses (repère, rue, immeuble…).'; end if;
  if sz not in ('petit', 'moyen', 'volumineux') then raise exception 'Type de colis invalide.'; end if;
  if length(btrim(coalesce(_p->>'parcel_description', ''))) < 2 then raise exception 'Précisez de quel genre de colis il s''agit (chaussures, téléphone, cosmétiques…).'; end if;
  if nullif(_p->>'pickup_lat', '') is not null and (((_p->>'pickup_lat')::float8) not between 1.5 and 13.5 or ((_p->>'pickup_lng')::float8) not between 8 and 16.5) then
    raise exception 'Position hors du Cameroun : réessayez le partage de position.';
  end if;
  if nullif(regexp_replace(coalesce(_p->>'declared_value', ''), '\D', '', 'g'), '') is null then raise exception 'Indiquez la valeur approximative du colis (en FCFA).'; end if;
  if coalesce(_p->>'payment_method', '') not in ('especes_expediteur', 'especes_destinataire', 'momo_livreur') then raise exception 'Choisissez le mode de paiement.'; end if;
  if nullif(_p->>'scheduled_at', '') is not null then
    sched := (_p->>'scheduled_at')::timestamptz;
    if sched < now() + interval '30 minutes' then raise exception 'Une livraison programmée doit être prévue au moins 30 minutes à l''avance.'; end if;
    if sched > now() + interval '14 days' then raise exception 'Une livraison peut être programmée jusqu''à 14 jours à l''avance.'; end if;
  end if;
  -- prix calculé ici : offre choisie (si elle est toujours valable) ou la moins chère, sinon prix Amachia du quartier
  select * into o from public.net_request_offers_raw(pk.id, dp.id, sz, '{}',
      coalesce(nullif(_p->>'pickup_lat', '')::float8, case when nullif(_p->>'approx_lat', '')::float8 between 1.5 and 13.5 then (_p->>'approx_lat')::float8 end),
      coalesce(nullif(_p->>'pickup_lng', '')::float8, case when nullif(_p->>'approx_lng', '')::float8 between 8 and 16.5 then (_p->>'approx_lng')::float8 end)) x
    where tar is null or x.tariff_id = tar order by x.distance_km nulls last, x.price, x.covers_pickup desc, x.done desc limit 1;
  if tar is not null and o.tariff_id is null then raise exception 'Ce livreur n''est plus disponible : choisissez une autre offre.'; end if;
  loop
    code := 'AP-' || upper(substr(translate(encode(extensions.gen_random_bytes(6), 'base64'), '+/=0O1Il', ''), 1, 6));
    exit when length(code) = 9 and not exists (select 1 from delivery_requests where tracking_code = code);
  end loop;
  insert into delivery_requests (tracking_code, sender_user_id, sender_name, sender_phone, recipient_name, recipient_phone,
    pickup_district_id, pickup_address, dropoff_district_id, dropoff_address, parcel_size, parcel_description, scheduled_at, note,
    payment_method, mode, price, consent_at, pickup_lat, pickup_lng, pickup_loc_at, pickup_accuracy)
  values (code, uid, left(btrim(_p->>'sender_name'), 80), sp, left(btrim(_p->>'recipient_name'), 80), rp,
    pk.id, left(btrim(_p->>'pickup_address'), 300), dp.id, left(btrim(_p->>'dropoff_address'), 300), sz, nullif(left(btrim(coalesce(_p->>'parcel_description', '')), 200), ''),
    sched, nullif(left(btrim(coalesce(_p->>'note', '')), 300), ''), _p->>'payment_method', case when tar is null then 'auto' else 'manuel' end,
    coalesce(o.price, public.net_default_fee(dp.id)), now(),
    nullif(_p->>'pickup_lat', '')::float8, nullif(_p->>'pickup_lng', '')::float8, case when nullif(_p->>'pickup_lat', '') is not null then now() end, nullif(_p->>'pickup_accuracy', '')::numeric::int)
  returning id into rid;
  -- valeur déclarée : au-delà du plafond global, validation par Amachia Prime avant l'envoi aux livreurs
  update delivery_requests set declared_value = least(regexp_replace(_p->>'declared_value', '\D', '', 'g')::bigint, 2000000000)::int,
    value_review = regexp_replace(_p->>'declared_value', '\D', '', 'g')::bigint > (select global_cap from security_settings where id = 1)
  where id = rid;
  if nullif(_p->>'parcel_photo', '') is not null then update delivery_requests set parcel_photo = left(_p->>'parcel_photo', 300) where id = rid; end if;
  perform public.net_req_event(rid, 'en_attente', 'Demande créée');
  if (select value_review from delivery_requests where id = rid) then
    perform public.net_req_event(rid, 'en_attente', 'Colis de valeur : vérification par l''équipe Amachia Prime avant l''envoi au livreur');
  else
    perform public.net_request_assign(rid, o.tariff_id);
  end if;
  return jsonb_build_object('tracking_code', code, 'price', coalesce(o.price, public.net_default_fee(dp.id)), 'distance_km', o.distance_km, 'eta_min', o.eta_min);
end $function$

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
  -- colis de valeur pas encore validé par l'administration : pas d'attribution
  if r.value_review and r.value_approved_at is null then return; end if;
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
    -- livreur indépendant dont le plafond de valeur est trop bas : offre suivante
    if o.carrier_id is null and r.value_approved_at is null and coalesce(r.declared_value, 0) > coalesce(public.courier_cap(o.courier_id), 0) then
      update delivery_requests set tried = tried || o.courier_id where id = r.id returning * into r;
      continue;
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
      and (r.value_approved_at is not null or coalesce(r.declared_value, 0) <= coalesce(public.courier_cap(c.id), 0))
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
