-- =====================================================================
-- Amachia Prime — réseau de livraison (livreurs indépendants + entreprises)
-- Additif : réutilise carriers (entreprises), couriers (livreurs), cm_districts
-- (référentiel unique des quartiers), deliveries (courses), courier_payouts.
-- Toutes les écritures passent par des fonctions SECURITY DEFINER (auth.uid()),
-- le type de compte et le statut sont décidés côté base, jamais par le navigateur.
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Colonnes ajoutées
-- ---------------------------------------------------------------------
alter table public.carriers
  add column if not exists owner_user_id uuid unique references auth.users(id) on delete set null,
  add column if not exists rccm_niu text,
  add column if not exists manager_name text,
  add column if not exists momo_number text,
  add column if not exists momo_network text,
  add column if not exists network_status text,
  add column if not exists consent_at timestamptz,
  add column if not exists reviewed_at timestamptz,
  add column if not exists review_note text,
  add column if not exists rccm_path text,
  add column if not exists updated_at timestamptz default now();
do $$ begin
  alter table public.carriers add constraint carriers_network_status_check check (network_status is null or network_status in ('en_attente','actif','suspendu','refuse'));
exception when duplicate_object then null; end $$;
do $$ begin
  alter table public.carriers add constraint carriers_momo_network_check check (momo_network is null or momo_network in ('mtn','orange'));
exception when duplicate_object then null; end $$;

alter table public.couriers
  add column if not exists network_kind text,
  add column if not exists network_status text,
  add column if not exists momo_number text,
  add column if not exists momo_network text,
  add column if not exists consent_at timestamptz,
  add column if not exists reviewed_at timestamptz,
  add column if not exists review_note text,
  add column if not exists company_disabled boolean not null default false;
do $$ begin
  alter table public.couriers add constraint couriers_network_kind_check check (network_kind is null or network_kind in ('independant','entreprise'));
exception when duplicate_object then null; end $$;
do $$ begin
  alter table public.couriers add constraint couriers_network_status_check check (network_status is null or network_status in ('en_attente','actif','suspendu','refuse'));
exception when duplicate_object then null; end $$;
do $$ begin
  alter table public.couriers add constraint couriers_momo_network_check check (momo_network is null or momo_network in ('mtn','orange'));
exception when duplicate_object then null; end $$;

-- plafond de prix fixé par l'admin pour un quartier (null = pas de plafond)
alter table public.cm_districts add column if not exists tariff_cap integer check (tariff_cap is null or tariff_cap > 0);

-- offre choisie par le client à la commande
alter table public.orders
  add column if not exists delivery_tariff_id uuid,
  add column if not exists delivery_tariff_price integer;

-- ---------------------------------------------------------------------
-- 2. Tarifs par quartier
-- ---------------------------------------------------------------------
create table if not exists public.delivery_tariffs (
  id uuid primary key default gen_random_uuid(),
  carrier_id uuid references public.carriers(id) on delete cascade,
  courier_id uuid references public.couriers(id) on delete cascade,
  district_id bigint not null references public.cm_districts(id) on delete cascade,
  price integer check (price is null or (price >= 100 and price <= 100000)),
  is_active boolean not null default true,
  admin_suspended boolean not null default false,
  admin_note text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint delivery_tariffs_one_owner check (num_nonnulls(carrier_id, courier_id) = 1)
);
create unique index if not exists delivery_tariffs_carrier_district on public.delivery_tariffs (carrier_id, district_id) where carrier_id is not null;
create unique index if not exists delivery_tariffs_courier_district on public.delivery_tariffs (courier_id, district_id) where courier_id is not null;
create index if not exists delivery_tariffs_district on public.delivery_tariffs (district_id) where is_active and not admin_suspended;
create index if not exists orders_delivery_tariff on public.orders (delivery_tariff_id) where delivery_tariff_id is not null;
create index if not exists couriers_carrier on public.couriers (carrier_id);
create index if not exists deliveries_courier on public.deliveries (courier_id, status);
create index if not exists deliveries_carrier on public.deliveries (carrier_id, status);

alter table public.delivery_tariffs enable row level security;
-- lecture publique (prix et quartier : informations publiques ; sert au temps réel côté client)
drop policy if exists "Tarifs lisibles" on public.delivery_tariffs;
create policy "Tarifs lisibles" on public.delivery_tariffs for select using (true);
-- aucune écriture directe : uniquement via les fonctions ci-dessous

do $$ begin
  alter publication supabase_realtime add table public.delivery_tariffs;
exception when duplicate_object then null; when undefined_object then null; end $$;

-- ---------------------------------------------------------------------
-- 3. Journal des accès aux données sensibles (loi 2024/017) + frein anti-abus
-- ---------------------------------------------------------------------
create table if not exists public.network_access_log (
  id bigserial primary key,
  actor uuid,
  action text not null,
  target_kind text,
  target_id uuid,
  detail text,
  at timestamptz not null default now()
);
alter table public.network_access_log enable row level security;
create index if not exists network_access_log_at on public.network_access_log (at desc);

create table if not exists public.network_rate (
  id bigserial primary key,
  uid uuid,
  action text not null,
  at timestamptz not null default now()
);
alter table public.network_rate enable row level security;
create index if not exists network_rate_lookup on public.network_rate (uid, action, at desc);

create or replace function public.net_log(_action text, _kind text, _id uuid, _detail text default null)
returns void language sql security definer set search_path = public as $$
  insert into network_access_log (actor, action, target_kind, target_id, detail) values (auth.uid(), _action, _kind, _id, left(_detail, 500));
$$;
revoke execute on function public.net_log(text, text, uuid, text) from public, anon, authenticated;

create or replace function public.net_throttle(_action text, _max int, _window interval)
returns void language plpgsql security definer set search_path = public as $$
begin
  if (select count(*) from network_rate where uid is not distinct from auth.uid() and action = _action and at > now() - _window) >= _max then
    raise exception 'Trop de tentatives : réessayez dans quelques minutes.' using errcode = 'P0001';
  end if;
  insert into network_rate (uid, action) values (auth.uid(), _action);
end $$;
revoke execute on function public.net_throttle(text, int, interval) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 4. Aides internes
-- ---------------------------------------------------------------------
create or replace function public.net_phone9(_p text) returns text language sql immutable as $$
  select right(regexp_replace(coalesce(_p, ''), '\D', '', 'g'), 9)
$$;

create or replace function public.net_my_courier() returns public.couriers
language sql stable security definer set search_path = public as $$
  select * from couriers where user_id = auth.uid() and network_kind = 'independant' limit 1
$$;
create or replace function public.net_my_carrier() returns public.carriers
language sql stable security definer set search_path = public as $$
  select * from carriers where owner_user_id = auth.uid() limit 1
$$;
revoke execute on function public.net_my_courier() from public, anon;
revoke execute on function public.net_my_carrier() from public, anon;

-- prix effectif d'un tarif (plafond admin appliqué)
create or replace function public.net_effective_price(_price int, _cap int) returns int
language sql immutable as $$ select case when _price is null then null when _cap is null then _price else least(_price, _cap) end $$;

-- une offre est-elle visible par les clients ?
create or replace function public.net_tariff_live(t public.delivery_tariffs) returns boolean
language sql stable security definer set search_path = public as $$
  select t.is_active and not t.admin_suspended and t.price is not null and (
    (t.courier_id is not null and exists (select 1 from couriers c where c.id = t.courier_id and c.network_status = 'actif' and c.status = 'active' and c.availability <> 'offline'))
    or (t.carrier_id is not null and exists (select 1 from carriers k where k.id = t.carrier_id and k.network_status = 'actif' and k.is_active)
        and exists (select 1 from couriers c where c.carrier_id = t.carrier_id and c.status = 'active' and not c.company_disabled))
  )
$$;

-- ---------------------------------------------------------------------
-- 5. Inscription
-- ---------------------------------------------------------------------
create or replace function public.net_check_districts(_city text, _ids bigint[]) returns bigint[]
language plpgsql stable security definer set search_path = public as $$
declare out_ bigint[];
begin
  select coalesce(array_agg(d.id), '{}') into out_ from cm_districts d
  where d.id = any(coalesce(_ids, '{}')) and d.is_active and lower(d.city) = lower(btrim(coalesce(_city, '')));
  if cardinality(out_) = 0 then raise exception 'Choisissez au moins un quartier couvert dans votre ville.'; end if;
  if cardinality(out_) > 120 then raise exception 'Trop de quartiers sélectionnés.'; end if;
  return out_;
end $$;
revoke execute on function public.net_check_districts(text, bigint[]) from public, anon;

-- Livreur indépendant : le compte EST le livreur. Statut initial : en attente de validation.
create or replace function public.net_register_independent(_p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); ph text := public.net_phone9(_p->>'phone'); mo text := public.net_phone9(_p->>'momo_number');
  veh text := _p->>'transport'; ids bigint[]; cid uuid; d bigint;
begin
  if uid is null then raise exception 'Connectez-vous d''abord (vérification de votre e-mail).'; end if;
  perform public.net_throttle('register', 5, interval '1 hour');
  if exists (select 1 from couriers where user_id = uid) or exists (select 1 from carriers where owner_user_id = uid) then
    raise exception 'Un compte Amachia Prime existe déjà pour cet e-mail.';
  end if;
  if coalesce((_p->>'consent')::boolean, false) is not true then raise exception 'Vous devez accepter le traitement de vos données personnelles.'; end if;
  if length(btrim(coalesce(_p->>'full_name', ''))) < 3 then raise exception 'Indiquez votre nom complet.'; end if;
  if ph !~ '^6\d{8}$' then raise exception 'Numéro de téléphone invalide (9 chiffres, commence par 6).'; end if;
  if mo !~ '^6\d{8}$' then raise exception 'Numéro Mobile Money / Orange Money invalide.'; end if;
  if coalesce(_p->>'momo_network', '') not in ('mtn', 'orange') then raise exception 'Choisissez MTN Mobile Money ou Orange Money.'; end if;
  if veh not in ('moto', 'voiture', 'velo', 'pied') then raise exception 'Choisissez votre moyen de transport.'; end if;
  if veh in ('moto', 'voiture') and length(btrim(coalesce(_p->>'vehicle_plate', ''))) < 4 then raise exception 'Indiquez l''immatriculation du véhicule.'; end if;
  if coalesce(_p->>'id_front_path', '') !~ ('^net/' || uid::text || '/') then raise exception 'Ajoutez votre pièce d''identité.'; end if;
  if exists (select 1 from couriers where public.net_phone9(phone) = ph) then raise exception 'Ce numéro de téléphone est déjà utilisé par un livreur.'; end if;
  ids := public.net_check_districts(_p->>'city', array(select jsonb_array_elements_text(coalesce(_p->'districts', '[]'))::bigint));
  insert into couriers (full_name, phone, email, photo_url, city, districts, vehicle_type, vehicle_plate, status, availability, user_id,
    id_front_path, id_back_path, network_kind, network_status, momo_number, momo_network, consent_at, pay_per_delivery)
  values (left(btrim(_p->>'full_name'), 80), ph, nullif(lower(btrim(coalesce(_p->>'email', ''))), ''), nullif(_p->>'photo_url', ''),
    btrim(_p->>'city'), array(select name from cm_districts where id = any(ids)), veh, nullif(upper(btrim(coalesce(_p->>'vehicle_plate', ''))), ''),
    'suspended', 'offline', uid, _p->>'id_front_path', nullif(_p->>'id_back_path', ''), 'independant', 'en_attente', mo, _p->>'momo_network', now(), 0)
  returning id into cid;
  foreach d in array ids loop
    insert into delivery_tariffs (courier_id, district_id, price) values (cid, d, null) on conflict do nothing;
  end loop;
  perform public.net_log('register_independent', 'courier', cid);
  return jsonb_build_object('ok', true, 'kind', 'independant');
end $$;

-- Entreprise de livraison : compte qui gère plusieurs livreurs.
create or replace function public.net_register_company(_p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); ph text := public.net_phone9(_p->>'phone'); mo text := public.net_phone9(_p->>'momo_number');
  ids bigint[]; kid uuid; d bigint; em text := lower(btrim(coalesce(_p->>'email', '')));
begin
  if uid is null then raise exception 'Connectez-vous d''abord (vérification de votre e-mail).'; end if;
  perform public.net_throttle('register', 5, interval '1 hour');
  if exists (select 1 from couriers where user_id = uid) or exists (select 1 from carriers where owner_user_id = uid) then
    raise exception 'Un compte Amachia Prime existe déjà pour cet e-mail.';
  end if;
  if coalesce((_p->>'consent')::boolean, false) is not true then raise exception 'Vous devez accepter le traitement des données personnelles.'; end if;
  if length(btrim(coalesce(_p->>'company_name', ''))) < 2 then raise exception 'Indiquez le nom de l''entreprise.'; end if;
  if length(btrim(coalesce(_p->>'rccm_niu', ''))) < 5 then raise exception 'Indiquez le RCCM ou le NIU de l''entreprise.'; end if;
  if length(btrim(coalesce(_p->>'manager_name', ''))) < 3 then raise exception 'Indiquez le nom du responsable.'; end if;
  if ph !~ '^6\d{8}$' then raise exception 'Numéro de téléphone invalide (9 chiffres, commence par 6).'; end if;
  if em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Adresse e-mail invalide.'; end if;
  if mo !~ '^6\d{8}$' then raise exception 'Numéro Mobile Money / Orange Money invalide.'; end if;
  if coalesce(_p->>'momo_network', '') not in ('mtn', 'orange') then raise exception 'Choisissez MTN Mobile Money ou Orange Money.'; end if;
  if nullif(_p->>'rccm_path', '') is not null and (_p->>'rccm_path') !~ ('^net/' || uid::text || '/') then raise exception 'Document RCCM invalide.'; end if;
  if exists (select 1 from carriers where lower(btrim(name)) = lower(btrim(_p->>'company_name'))) then raise exception 'Une entreprise porte déjà ce nom sur Amachia Prime.'; end if;
  ids := public.net_check_districts(_p->>'city', array(select jsonb_array_elements_text(coalesce(_p->'districts', '[]'))::bigint));
  insert into carriers (name, logo_url, contact_name, phone, email, city, cities, is_active, owner_user_id, rccm_niu, manager_name,
    momo_number, momo_network, network_status, consent_at, rccm_path)
  values (left(btrim(_p->>'company_name'), 80), nullif(_p->>'logo_url', ''), left(btrim(_p->>'manager_name'), 80), ph, em, btrim(_p->>'city'),
    array[btrim(_p->>'city')], false, uid, upper(btrim(_p->>'rccm_niu')), left(btrim(_p->>'manager_name'), 80), mo, _p->>'momo_network', 'en_attente', now(),
    nullif(_p->>'rccm_path', ''))
  returning id into kid;
  foreach d in array ids loop
    insert into delivery_tariffs (carrier_id, district_id, price) values (kid, d, null) on conflict do nothing;
  end loop;
  perform public.net_log('register_company', 'carrier', kid);
  return jsonb_build_object('ok', true, 'kind', 'entreprise');
end $$;

-- ---------------------------------------------------------------------
-- 6. Mon compte
-- ---------------------------------------------------------------------
create or replace function public.net_stats(_courier uuid, _carrier uuid, _since timestamptz)
returns jsonb language sql stable security definer set search_path = public as $$
  with d as (
    select * from deliveries x
    where (_courier is not null and x.courier_id = _courier) or (_carrier is not null and x.carrier_id = _carrier)
  )
  select jsonb_build_object(
    'today_total', (select count(*) from d where d.assigned_at::date = current_date or d.status in ('assigned', 'picked_up', 'in_transit')),
    'today_done', (select count(*) from d where d.status = 'delivered' and d.delivered_at::date = current_date),
    'today_earnings', (select coalesce(sum(d.courier_pay), 0) from d where d.status = 'delivered' and d.delivered_at::date = current_date),
    'in_progress', (select count(*) from d where d.status in ('assigned', 'picked_up', 'in_transit')),
    'period_done', (select count(*) from d where d.status = 'delivered' and d.delivered_at >= _since),
    'period_failed', (select count(*) from d where d.status = 'failed' and d.failed_at >= _since),
    'period_earnings', (select coalesce(sum(d.courier_pay), 0) from d where d.status = 'delivered' and d.delivered_at >= _since),
    'total_done', (select count(*) from d where d.status = 'delivered'),
    'total_failed', (select count(*) from d where d.status = 'failed'),
    'earned_total', (select coalesce(sum(d.courier_pay), 0) from d where d.status = 'delivered'),
    'avg_minutes', (select round(avg(extract(epoch from (d.delivered_at - d.assigned_at)) / 60)) from d where d.status = 'delivered' and d.delivered_at >= _since),
    'paid_total', (select coalesce(sum(p.amount), 0) from courier_payouts p
                   where (_courier is not null and p.courier_id = _courier) or (_carrier is not null and p.courier_id in (select id from couriers where carrier_id = _carrier)))
  )
$$;
revoke execute on function public.net_stats(uuid, uuid, timestamptz) from public, anon, authenticated;

create or replace function public.net_me()
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers := public.net_my_courier(); k carriers := public.net_my_carrier(); since timestamptz := date_trunc('month', now());
begin
  if auth.uid() is null then return null; end if;
  if c.id is not null then
    return jsonb_build_object('kind', 'independant', 'status', c.network_status, 'review_note', c.review_note,
      'profile', jsonb_build_object('id', c.id, 'full_name', c.full_name, 'phone', c.phone, 'email', c.email, 'photo_url', c.photo_url, 'city', c.city,
        'transport', c.vehicle_type, 'vehicle_plate', c.vehicle_plate, 'momo_number', c.momo_number, 'momo_network', c.momo_network,
        'available', c.availability <> 'offline', 'courier_code', c.courier_code, 'has_id', c.id_front_path is not null, 'created_at', c.created_at),
      'stats', public.net_stats(c.id, null, since));
  elsif k.id is not null then
    return jsonb_build_object('kind', 'entreprise', 'status', k.network_status, 'review_note', k.review_note,
      'profile', jsonb_build_object('id', k.id, 'company_name', k.name, 'rccm_niu', k.rccm_niu, 'manager_name', k.manager_name, 'phone', k.phone,
        'email', k.email, 'city', k.city, 'logo_url', k.logo_url, 'momo_number', k.momo_number, 'momo_network', k.momo_network, 'created_at', k.created_at,
        'couriers', (select count(*) from couriers where carrier_id = k.id), 'couriers_active', (select count(*) from couriers where carrier_id = k.id and status = 'active' and not company_disabled)),
      'stats', public.net_stats(null, k.id, since));
  end if;
  return jsonb_build_object('kind', null);
end $$;

create or replace function public.net_update_profile(_p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers := public.net_my_courier(); k carriers := public.net_my_carrier(); mo text := public.net_phone9(_p->>'momo_number');
begin
  if mo <> '' and mo !~ '^6\d{8}$' then raise exception 'Numéro Mobile Money / Orange Money invalide.'; end if;
  if coalesce(_p->>'momo_network', 'mtn') not in ('mtn', 'orange') then raise exception 'Réseau Mobile Money invalide.'; end if;
  if c.id is not null then
    if coalesce(_p->>'transport', c.vehicle_type) not in ('moto', 'voiture', 'velo', 'pied') then raise exception 'Moyen de transport invalide.'; end if;
    update couriers set photo_url = coalesce(nullif(_p->>'photo_url', ''), photo_url),
      vehicle_type = coalesce(_p->>'transport', vehicle_type), vehicle_plate = coalesce(nullif(upper(btrim(coalesce(_p->>'vehicle_plate', ''))), ''), vehicle_plate),
      momo_number = coalesce(nullif(mo, ''), momo_number), momo_network = coalesce(_p->>'momo_network', momo_network),
      email = coalesce(nullif(lower(btrim(coalesce(_p->>'email', ''))), ''), email)
    where id = c.id;
  elsif k.id is not null then
    update carriers set logo_url = coalesce(nullif(_p->>'logo_url', ''), logo_url),
      manager_name = coalesce(nullif(btrim(coalesce(_p->>'manager_name', '')), ''), manager_name),
      momo_number = coalesce(nullif(mo, ''), momo_number), momo_network = coalesce(_p->>'momo_network', momo_network), updated_at = now()
    where id = k.id;
  else raise exception 'Compte introuvable.'; end if;
  return public.net_me();
end $$;

create or replace function public.net_set_available(_on boolean)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers := public.net_my_courier();
begin
  if c.id is null then raise exception 'Réservé aux livreurs indépendants.'; end if;
  if c.network_status <> 'actif' then raise exception 'Votre compte doit d''abord être validé par Amachia.'; end if;
  update couriers set availability = case when _on then (case when availability = 'busy' then 'busy' else 'available' end) else 'offline' end where id = c.id;
  return jsonb_build_object('available', _on);
end $$;

-- ---------------------------------------------------------------------
-- 7. Tarifs par quartier (espace livreur / entreprise)
-- ---------------------------------------------------------------------
create or replace function public.net_tariffs()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare c couriers := public.net_my_courier(); k carriers := public.net_my_carrier();
begin
  if c.id is null and k.id is null then raise exception 'Compte introuvable.'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'district_id', d.id, 'district', d.name, 'city', d.city, 'price', t.price,
      'effective_price', public.net_effective_price(t.price, d.tariff_cap), 'cap', d.tariff_cap, 'is_active', t.is_active,
      'admin_suspended', t.admin_suspended, 'admin_note', t.admin_note, 'live', public.net_tariff_live(t), 'updated_at', t.updated_at,
      'competitors', (select count(*) from delivery_tariffs o where o.district_id = t.district_id and o.id <> t.id and public.net_tariff_live(o)),
      'best_price', (select min(public.net_effective_price(o.price, d.tariff_cap)) from delivery_tariffs o where o.district_id = t.district_id and o.id <> t.id and public.net_tariff_live(o)))
    order by d.city, d.name)
    from delivery_tariffs t join cm_districts d on d.id = t.district_id
    where (c.id is not null and t.courier_id = c.id) or (k.id is not null and t.carrier_id = k.id)), '[]'::jsonb);
end $$;

create or replace function public.net_set_tariff(_district bigint, _price int, _active boolean default true)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers := public.net_my_courier(); k carriers := public.net_my_carrier(); d cm_districts; t delivery_tariffs;
begin
  if c.id is null and k.id is null then raise exception 'Compte introuvable.'; end if;
  perform public.net_throttle('tariff', 300, interval '10 minutes');
  select * into d from cm_districts where id = _district and is_active;
  if d.id is null then raise exception 'Quartier inconnu : choisissez-le dans la liste.'; end if;
  if _price is not null and (_price < 100 or _price > 100000) then raise exception 'Le tarif doit être compris entre 100 et 100 000 FCFA.'; end if;
  if _price is not null and _price % 25 <> 0 then raise exception 'Le tarif doit être un multiple de 25 FCFA.'; end if;
  if c.id is not null then
    insert into delivery_tariffs (courier_id, district_id, price, is_active) values (c.id, d.id, _price, coalesce(_active, true))
    on conflict (courier_id, district_id) where courier_id is not null do update set price = excluded.price, is_active = excluded.is_active, updated_at = now()
    returning * into t;
  else
    insert into delivery_tariffs (carrier_id, district_id, price, is_active) values (k.id, d.id, _price, coalesce(_active, true))
    on conflict (carrier_id, district_id) where carrier_id is not null do update set price = excluded.price, is_active = excluded.is_active, updated_at = now()
    returning * into t;
  end if;
  return jsonb_build_object('id', t.id, 'price', t.price, 'effective_price', public.net_effective_price(t.price, d.tariff_cap), 'cap', d.tariff_cap);
end $$;

create or replace function public.net_remove_tariff(_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare c couriers := public.net_my_courier(); k carriers := public.net_my_carrier();
begin
  delete from delivery_tariffs where id = _id and ((c.id is not null and courier_id = c.id) or (k.id is not null and carrier_id = k.id));
end $$;

-- ---------------------------------------------------------------------
-- 8. Courses : à prendre, en cours, historique
-- ---------------------------------------------------------------------
create or replace function public.net_jobs(_scope text default 'open', _limit int default 50, _offset int default 0)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare c couriers := public.net_my_courier(); k carriers := public.net_my_carrier(); lim int := least(greatest(coalesce(_limit, 50), 1), 200);
begin
  if c.id is null and k.id is null then raise exception 'Compte introuvable.'; end if;
  if _scope = 'open' then
    -- commandes où le client a choisi mon offre, pas encore prises en charge
    return coalesce((select jsonb_agg(x) from (
      select jsonb_build_object('order_id', o.id, 'order_number', o.order_number, 'city', o.city, 'district', o.district,
        'price', o.delivery_tariff_price, 'status', o.status, 'created_at', o.created_at, 'items', (select count(*) from order_items i where i.order_id = o.id)) x
      from orders o join delivery_tariffs t on t.id = o.delivery_tariff_id
      where ((c.id is not null and t.courier_id = c.id) or (k.id is not null and t.carrier_id = k.id))
        and o.status not in ('Annulée', 'Livrée') and not exists (select 1 from deliveries dl where dl.order_id = o.id)
      order by o.created_at limit lim offset coalesce(_offset, 0)) s), '[]'::jsonb);
  end if;
  return coalesce((select jsonb_agg(x) from (
    select jsonb_build_object('id', d.id, 'order_id', d.order_id, 'order_number', o.order_number, 'district', o.district, 'city', o.city,
      'status', d.status, 'pay', d.courier_pay, 'courier', cc.full_name, 'courier_id', d.courier_id, 'assigned_at', d.assigned_at,
      'picked_at', d.picked_at, 'delivered_at', d.delivered_at, 'failed_at', d.failed_at,
      'minutes', case when d.delivered_at is not null then round(extract(epoch from (d.delivered_at - d.assigned_at)) / 60) end) x
    from deliveries d join orders o on o.id = d.order_id left join couriers cc on cc.id = d.courier_id
    where ((c.id is not null and d.courier_id = c.id) or (k.id is not null and d.carrier_id = k.id))
      and (_scope = 'all' or (_scope = 'active' and d.status in ('assigned', 'picked_up', 'in_transit')) or (_scope = 'done' and d.status in ('delivered', 'failed')))
    order by coalesce(d.delivered_at, d.failed_at, d.assigned_at) desc limit lim offset coalesce(_offset, 0)) s), '[]'::jsonb);
end $$;

-- prendre une commande (indépendant : pour soi ; entreprise : l'attribuer à un de ses livreurs)
create or replace function public.net_take_order(_order uuid, _courier uuid default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers := public.net_my_courier(); k carriers := public.net_my_carrier(); o orders; t delivery_tariffs; who couriers;
begin
  select * into o from orders where id = _order for update;
  if o.id is null then raise exception 'Commande introuvable.'; end if;
  select * into t from delivery_tariffs where id = o.delivery_tariff_id;
  if t.id is null or not coalesce((c.id is not null and t.courier_id is not distinct from c.id) or (k.id is not null and t.carrier_id is not distinct from k.id), false) then raise exception 'Cette commande ne vous est pas destinée.'; end if;
  if o.status in ('Annulée', 'Livrée') then raise exception 'Cette commande est déjà terminée.'; end if;
  if exists (select 1 from deliveries where order_id = o.id) then raise exception 'Cette commande est déjà prise en charge.'; end if;
  if c.id is not null then
    if c.network_status <> 'actif' or c.status <> 'active' then raise exception 'Votre compte n''est pas actif.'; end if;
    who := c;
  else
    if k.network_status <> 'actif' then raise exception 'Votre entreprise n''est pas encore validée.'; end if;
    select * into who from couriers where id = _courier and carrier_id = k.id and status = 'active' and not company_disabled;
    if who.id is null then raise exception 'Choisissez un de vos livreurs actifs.'; end if;
  end if;
  insert into deliveries (order_id, courier_id, carrier_id, courier_pay, status)
  values (o.id, who.id, who.carrier_id, coalesce(o.delivery_tariff_price, 0), 'assigned');
  update couriers set availability = 'busy' where id = who.id and availability = 'available';
  perform public.add_order_event(o.id, 'courier_assigned', 'Livreur affecté : ' || split_part(who.full_name, ' ', 1));
  return jsonb_build_object('ok', true, 'courier', who.full_name);
end $$;

-- ---------------------------------------------------------------------
-- 9. Entreprise : gestion des livreurs + performances
-- ---------------------------------------------------------------------
create or replace function public.net_company_couriers(_days int default 30)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare k carriers := public.net_my_carrier(); since timestamptz := now() - make_interval(days => least(greatest(coalesce(_days, 30), 1), 366));
begin
  if k.id is null then raise exception 'Réservé aux entreprises.'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'full_name', c.full_name, 'phone', c.phone, 'transport', c.vehicle_type,
      'vehicle_plate', c.vehicle_plate, 'districts', c.districts, 'status', c.status, 'disabled', c.company_disabled, 'availability', c.availability,
      'activated', c.user_id is not null, 'courier_code', c.courier_code, 'photo_url', c.photo_url, 'has_id', c.id_front_path is not null,
      'last_seen_at', c.last_seen_at,
      'stats', public.net_stats(c.id, null, since)) order by c.full_name)
    from couriers c where c.carrier_id = k.id), '[]'::jsonb);
end $$;

create or replace function public.net_company_save_courier(_p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare k carriers := public.net_my_carrier(); ph text := public.net_phone9(_p->>'phone'); veh text := coalesce(_p->>'transport', 'moto');
  cid uuid := nullif(_p->>'id', '')::uuid; ex couriers;
begin
  if k.id is null then raise exception 'Réservé aux entreprises.'; end if;
  if k.network_status <> 'actif' then raise exception 'Votre entreprise doit d''abord être validée par Amachia pour ajouter des livreurs.'; end if;
  perform public.net_throttle('company_courier', 60, interval '1 hour');
  if length(btrim(coalesce(_p->>'full_name', ''))) < 3 then raise exception 'Indiquez le nom complet du livreur.'; end if;
  if ph !~ '^6\d{8}$' then raise exception 'Numéro de téléphone invalide (9 chiffres, commence par 6).'; end if;
  if veh not in ('moto', 'voiture', 'velo', 'pied') then raise exception 'Moyen de transport invalide.'; end if;
  if veh in ('moto', 'voiture') and length(btrim(coalesce(_p->>'vehicle_plate', ''))) < 4 then raise exception 'Indiquez l''immatriculation du véhicule.'; end if;
  if nullif(_p->>'id_front_path', '') is not null and (_p->>'id_front_path') !~ ('^net/' || auth.uid()::text || '/') then raise exception 'Pièce d''identité invalide.'; end if;
  if exists (select 1 from couriers where public.net_phone9(phone) = ph and id is distinct from cid) then raise exception 'Ce numéro est déjà utilisé par un autre livreur.'; end if;
  if cid is null then
    if nullif(_p->>'id_front_path', '') is null then raise exception 'Ajoutez la pièce d''identité du livreur.'; end if;
    insert into couriers (full_name, phone, city, districts, vehicle_type, vehicle_plate, status, availability, carrier_id, id_front_path, id_back_path,
      network_kind, network_status, pay_per_delivery, photo_url)
    values (left(btrim(_p->>'full_name'), 80), ph, k.city, array(select jsonb_array_elements_text(coalesce(_p->'districts', '[]'))), veh,
      nullif(upper(btrim(coalesce(_p->>'vehicle_plate', ''))), ''), 'active', 'offline', k.id, _p->>'id_front_path', nullif(_p->>'id_back_path', ''),
      'entreprise', 'actif', 0, nullif(_p->>'photo_url', ''))
    returning id into cid;
    perform public.net_log('company_add_courier', 'courier', cid);
  else
    select * into ex from couriers where id = cid and carrier_id = k.id;
    if ex.id is null then raise exception 'Livreur introuvable dans votre équipe.'; end if;
    update couriers set full_name = left(btrim(_p->>'full_name'), 80), phone = ph, vehicle_type = veh,
      vehicle_plate = nullif(upper(btrim(coalesce(_p->>'vehicle_plate', ''))), ''),
      districts = array(select jsonb_array_elements_text(coalesce(_p->'districts', '[]'))),
      id_front_path = coalesce(nullif(_p->>'id_front_path', ''), id_front_path), id_back_path = coalesce(nullif(_p->>'id_back_path', ''), id_back_path),
      photo_url = coalesce(nullif(_p->>'photo_url', ''), photo_url)
    where id = cid;
    perform public.net_log('company_edit_courier', 'courier', cid);
  end if;
  return jsonb_build_object('id', cid);
end $$;

create or replace function public.net_company_set_courier(_id uuid, _enabled boolean)
returns void language plpgsql security definer set search_path = public as $$
declare k carriers := public.net_my_carrier();
begin
  if k.id is null then raise exception 'Réservé aux entreprises.'; end if;
  update couriers set company_disabled = not _enabled, availability = case when _enabled then availability else 'offline' end
  where id = _id and carrier_id = k.id;
  if not found then raise exception 'Livreur introuvable dans votre équipe.'; end if;
  perform public.net_log(case when _enabled then 'company_enable_courier' else 'company_disable_courier' end, 'courier', _id);
end $$;

-- code d'activation de l'app Prime pour un livreur de l'entreprise (comme dans l'admin)
create or replace function public.net_company_courier_code(_id uuid)
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare k carriers := public.net_my_carrier(); c couriers; code text := lpad((floor(random() * 1000000))::int::text, 6, '0');
begin
  if k.id is null or k.network_status <> 'actif' then raise exception 'Réservé aux entreprises validées.'; end if;
  perform public.net_throttle('courier_code', 20, interval '1 hour');
  select * into c from couriers where id = _id and carrier_id = k.id;
  if c.id is null then raise exception 'Livreur introuvable dans votre équipe.'; end if;
  if c.company_disabled or c.status <> 'active' then raise exception 'Ce livreur est désactivé.'; end if;
  update couriers set activation_hash = encode(digest(code || ':' || id::text, 'sha256'), 'hex'), activation_expires = now() + interval '72 hours', activation_attempts = 0 where id = c.id;
  perform public.net_log('company_courier_code', 'courier', c.id);
  return jsonb_build_object('code', code, 'phone', c.phone, 'expires_at', now() + interval '72 hours', 'activated', c.user_id is not null);
end $$;

-- accès à une pièce d'identité d'un livreur de l'équipe : contrôlé + journalisé (le site crée ensuite un lien temporaire)
create or replace function public.net_company_doc_path(_id uuid, _side text)
returns text language plpgsql security definer set search_path = public as $$
declare k carriers := public.net_my_carrier(); p text;
begin
  if k.id is null then raise exception 'Réservé aux entreprises.'; end if;
  select case when _side = 'back' then id_back_path else id_front_path end into p from couriers where id = _id and carrier_id = k.id;
  if p is null then raise exception 'Document introuvable.'; end if;
  perform public.net_log('company_view_id', 'courier', _id, _side);
  return p;
end $$;

create or replace function public.net_earnings(_days int default 90)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare c couriers := public.net_my_courier(); k carriers := public.net_my_carrier(); since date := current_date - least(greatest(coalesce(_days, 90), 7), 366);
begin
  if c.id is null and k.id is null then raise exception 'Compte introuvable.'; end if;
  return jsonb_build_object(
    'daily', coalesce((select jsonb_agg(jsonb_build_object('day', g.day, 'done', g.n, 'amount', g.amt) order by g.day) from (
        select d.delivered_at::date as day, count(*) as n, sum(d.courier_pay) amt from deliveries d
        where d.status = 'delivered' and d.delivered_at::date >= since and ((c.id is not null and d.courier_id = c.id) or (k.id is not null and d.carrier_id = k.id))
        group by 1) g), '[]'::jsonb),
    'by_courier', case when k.id is null then '[]'::jsonb else coalesce((select jsonb_agg(jsonb_build_object('courier', cc.full_name, 'done', g.n, 'amount', g.amt) order by g.amt desc) from (
        select d.courier_id, count(*) n, sum(d.courier_pay) amt from deliveries d
        where d.status = 'delivered' and d.delivered_at::date >= since and d.carrier_id = k.id group by 1) g join couriers cc on cc.id = g.courier_id), '[]'::jsonb) end,
    'payouts', coalesce((select jsonb_agg(jsonb_build_object('amount', p.amount, 'method', p.method, 'reference', p.reference, 'paid_at', p.paid_at, 'courier', cc.full_name) order by p.paid_at desc)
        from courier_payouts p join couriers cc on cc.id = p.courier_id
        where (c.id is not null and p.courier_id = c.id) or (k.id is not null and cc.carrier_id = k.id)), '[]'::jsonb),
    'totals', public.net_stats(c.id, k.id, since::timestamptz));
end $$;

-- ---------------------------------------------------------------------
-- 10. Côté client : offres de livraison pour un quartier
-- ---------------------------------------------------------------------
create or replace function public.delivery_offers(_city text, _district text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare d cm_districts;
begin
  select * into d from cm_districts where is_active and lower(city) = lower(btrim(coalesce(_city, ''))) and lower(name) = lower(btrim(coalesce(_district, ''))) limit 1;
  if d.id is null then return '[]'::jsonb; end if;
  return coalesce((select jsonb_agg(x order by (x->>'price')::int, x->>'name') from (
    select jsonb_build_object('id', t.id, 'price', public.net_effective_price(t.price, d.tariff_cap),
      'kind', case when t.courier_id is not null then 'independant' else 'entreprise' end,
      'name', coalesce(k.name, split_part(c.full_name, ' ', 1) || coalesce(' ' || left(nullif(split_part(c.full_name, ' ', 2), ''), 1) || '.', '')),
      'logo', coalesce(k.logo_url, c.photo_url), 'transport', c.vehicle_type,
      'done', (select count(*) from deliveries x where x.status = 'delivered' and ((t.courier_id is not null and x.courier_id = t.courier_id) or (t.carrier_id is not null and x.carrier_id = t.carrier_id)))) x
    from delivery_tariffs t left join couriers c on c.id = t.courier_id left join carriers k on k.id = t.carrier_id
    where t.district_id = d.id and public.net_tariff_live(t)) s), '[]'::jsonb);
end $$;
grant execute on function public.delivery_offers(text, text) to anon, authenticated;

-- ---------------------------------------------------------------------
-- 11. Admin : supervision du réseau
-- ---------------------------------------------------------------------
insert into public.admin_fn_sections (fn, sections) values
  ('admin_network_accounts', array['livreurs']), ('admin_network_review', array['livreurs']), ('admin_network_tariffs', array['livreurs']),
  ('admin_network_set_tariff', array['livreurs']), ('admin_network_set_cap', array['livreurs']), ('admin_network_doc', array['livreurs']),
  ('admin_network_log', array['livreurs'])
on conflict (fn) do update set sections = excluded.sections;

create or replace function public.admin_network_accounts(_status text default null, _kind text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare since timestamptz := now() - interval '30 days';
begin
  perform public.admin_guard('admin_network_accounts');
  return coalesce((select jsonb_agg(x order by x->>'status' = 'en_attente' desc, x->>'created_at' desc) from (
    select jsonb_build_object('kind', 'independant', 'id', c.id, 'name', c.full_name, 'phone', c.phone, 'email', c.email, 'city', c.city,
      'status', c.network_status, 'transport', c.vehicle_type, 'vehicle_plate', c.vehicle_plate, 'momo', c.momo_number, 'momo_network', c.momo_network,
      'photo_url', c.photo_url, 'has_id', c.id_front_path is not null, 'has_id_back', c.id_back_path is not null, 'created_at', c.created_at,
      'review_note', c.review_note, 'available', c.availability <> 'offline', 'courier_code', c.courier_code,
      'tariffs', (select count(*) from delivery_tariffs t where t.courier_id = c.id and t.price is not null),
      'stats', public.net_stats(c.id, null, since)) x
    from couriers c where c.network_kind = 'independant'
      and (_status is null or c.network_status = _status) and (_kind is null or _kind = 'independant')
    union all
    select jsonb_build_object('kind', 'entreprise', 'id', k.id, 'name', k.name, 'phone', k.phone, 'email', k.email, 'city', k.city,
      'status', k.network_status, 'rccm_niu', k.rccm_niu, 'manager_name', k.manager_name, 'momo', k.momo_number, 'momo_network', k.momo_network,
      'logo_url', k.logo_url, 'has_rccm', k.rccm_path is not null, 'created_at', k.created_at, 'review_note', k.review_note,
      'couriers', (select count(*) from couriers where carrier_id = k.id),
      'tariffs', (select count(*) from delivery_tariffs t where t.carrier_id = k.id and t.price is not null),
      'stats', public.net_stats(null, k.id, since))
    from carriers k where k.network_status is not null
      and (_status is null or k.network_status = _status) and (_kind is null or _kind = 'entreprise')) s), '[]'::jsonb);
end $$;

create or replace function public.admin_network_review(_kind text, _id uuid, _decision text, _note text default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_network_review');
  if _decision not in ('actif', 'suspendu', 'refuse') then raise exception 'Décision invalide.'; end if;
  if _decision = 'refuse' and length(btrim(coalesce(_note, ''))) < 3 then raise exception 'Indiquez le motif du refus.'; end if;
  if _kind = 'independant' then
    update couriers set network_status = _decision, review_note = nullif(btrim(coalesce(_note, '')), ''), reviewed_at = now(),
      status = case when _decision = 'actif' then 'active' else 'suspended' end,
      code_verified_at = case when _decision = 'actif' then coalesce(code_verified_at, now()) else code_verified_at end,
      availability = case when _decision = 'actif' then availability else 'offline' end
    where id = _id and network_kind = 'independant';
  elsif _kind = 'entreprise' then
    update carriers set network_status = _decision, review_note = nullif(btrim(coalesce(_note, '')), ''), reviewed_at = now(),
      is_active = (_decision = 'actif'), updated_at = now()
    where id = _id and network_status is not null;
    -- entreprise suspendue : ses livreurs ne reçoivent plus de courses
    if _decision <> 'actif' then update couriers set availability = 'offline' where carrier_id = _id; end if;
  else raise exception 'Type de compte invalide.'; end if;
  if not found then raise exception 'Compte introuvable.'; end if;
  perform public.net_log('admin_review_' || _decision, _kind, _id, _note);
  insert into admin_activity (user_id, kind, target, label) values (auth.uid(), 'action', '/admin/reseau-livraison',
    'Réseau de livraison : compte ' || _kind || ' → ' || _decision);
end $$;

create or replace function public.admin_network_tariffs(_city text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_network_tariffs');
  return coalesce((select jsonb_agg(jsonb_build_object('district_id', d.id, 'district', d.name, 'city', d.city, 'admin_fee', d.fee, 'cap', d.tariff_cap,
      'offers', (select coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'price', t.price, 'effective_price', public.net_effective_price(t.price, d.tariff_cap),
          'is_active', t.is_active, 'admin_suspended', t.admin_suspended, 'admin_note', t.admin_note, 'live', public.net_tariff_live(t), 'updated_at', t.updated_at,
          'kind', case when t.courier_id is not null then 'independant' else 'entreprise' end,
          'owner_id', coalesce(t.courier_id, t.carrier_id), 'name', coalesce(k.name, c.full_name)) order by t.price nulls last), '[]'::jsonb)
        from delivery_tariffs t left join couriers c on c.id = t.courier_id left join carriers k on k.id = t.carrier_id where t.district_id = d.id))
      order by d.city, d.name)
    from cm_districts d
    where d.is_active and (_city is null or lower(d.city) = lower(_city)) and exists (select 1 from delivery_tariffs t where t.district_id = d.id)), '[]'::jsonb);
end $$;

create or replace function public.admin_network_set_tariff(_id uuid, _suspended boolean, _note text default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_network_set_tariff');
  update delivery_tariffs set admin_suspended = _suspended, admin_note = nullif(btrim(coalesce(_note, '')), ''), updated_at = now() where id = _id;
  if not found then raise exception 'Tarif introuvable.'; end if;
  perform public.net_log(case when _suspended then 'admin_suspend_tariff' else 'admin_restore_tariff' end, 'tariff', _id, _note);
end $$;

create or replace function public.admin_network_set_cap(_district bigint, _cap int)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_network_set_cap');
  if _cap is not null and (_cap < 100 or _cap > 100000) then raise exception 'Plafond entre 100 et 100 000 FCFA.'; end if;
  update cm_districts set tariff_cap = _cap, updated_at = now() where id = _district;
  if not found then raise exception 'Quartier introuvable.'; end if;
  -- le temps réel côté client et livreurs suit la table des tarifs : on la « touche » pour ce quartier
  update delivery_tariffs set updated_at = now() where district_id = _district;
  perform public.net_log('admin_set_cap', 'district', null, _district::text || ' → ' || coalesce(_cap::text, 'aucun'));
end $$;

-- chemin d'un document (pièce d'identité / RCCM) : accès journalisé ; l'admin crée ensuite un lien temporaire
create or replace function public.admin_network_doc(_kind text, _id uuid, _side text default 'front')
returns text language plpgsql security definer set search_path = public as $$
declare p text;
begin
  perform public.admin_guard('admin_network_doc');
  if _kind = 'entreprise' then select rccm_path into p from carriers where id = _id;
  else select case when _side = 'back' then id_back_path else id_front_path end into p from couriers where id = _id; end if;
  if p is null then raise exception 'Document introuvable.'; end if;
  perform public.net_log('admin_view_doc', _kind, _id, _side);
  return p;
end $$;

create or replace function public.admin_network_log(_limit int default 100)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_network_log');
  return coalesce((select jsonb_agg(jsonb_build_object('at', l.at, 'action', l.action, 'kind', l.target_kind, 'target', l.target_id, 'detail', l.detail,
      'actor', coalesce((select full_name from couriers where user_id = l.actor limit 1), (select name from carriers where owner_user_id = l.actor limit 1),
                        (select coalesce(s.full_name, s.email) from admin_staff s where s.user_id = l.actor), 'Système')) order by l.at desc)
    from (select * from network_access_log order by at desc limit least(greatest(coalesce(_limit, 100), 1), 500)) l), '[]'::jsonb);
end $$;

-- ---------------------------------------------------------------------
-- 12. Stockage privé des documents (pièces d'identité, RCCM) : dossier net/<uid>/
-- ---------------------------------------------------------------------
drop policy if exists "courier-docs: reseau envoie" on storage.objects;
create policy "courier-docs: reseau envoie" on storage.objects for insert to authenticated
  with check (bucket_id = 'courier-docs' and (storage.foldername(name))[1] = 'net' and (storage.foldername(name))[2] = auth.uid()::text);
drop policy if exists "courier-docs: reseau lit" on storage.objects;
create policy "courier-docs: reseau lit" on storage.objects for select to authenticated
  using (bucket_id = 'courier-docs' and (storage.foldername(name))[1] = 'net' and (storage.foldername(name))[2] = auth.uid()::text);

-- ---------------------------------------------------------------------
-- 13. Droits d'exécution
-- ---------------------------------------------------------------------
revoke execute on function public.net_register_independent(jsonb), public.net_register_company(jsonb), public.net_me(), public.net_update_profile(jsonb),
  public.net_set_available(boolean), public.net_tariffs(), public.net_set_tariff(bigint, int, boolean), public.net_remove_tariff(uuid),
  public.net_jobs(text, int, int), public.net_take_order(uuid, uuid), public.net_company_couriers(int), public.net_company_save_courier(jsonb),
  public.net_company_set_courier(uuid, boolean), public.net_company_courier_code(uuid), public.net_company_doc_path(uuid, text), public.net_earnings(int)
  from public, anon;
grant execute on function public.net_register_independent(jsonb), public.net_register_company(jsonb), public.net_me(), public.net_update_profile(jsonb),
  public.net_set_available(boolean), public.net_tariffs(), public.net_set_tariff(bigint, int, boolean), public.net_remove_tariff(uuid),
  public.net_jobs(text, int, int), public.net_take_order(uuid, uuid), public.net_company_couriers(int), public.net_company_save_courier(jsonb),
  public.net_company_set_courier(uuid, boolean), public.net_company_courier_code(uuid), public.net_company_doc_path(uuid, text), public.net_earnings(int)
  to authenticated;
revoke execute on function public.net_tariff_live(public.delivery_tariffs) from public, anon, authenticated;
