-- =====================================================================================
-- Amachia Insights — Phase 2 : résumés du marché, écrans vendeur, formules, Business AI.
--   * les écrans et l'IA lisent UNIQUEMENT des résumés (agg_*), jamais les tables brutes ;
--   * confidentialité : une statistique sur des produits / catégories n'est renvoyée que si elle
--     concerne au moins N vendeurs distincts (réglable, 3 par défaut) ; aucun nom de vendeur ;
--     chiffres des autres vendeurs en fourchettes / pourcentages ; chiffre d'affaires exact
--     seulement au niveau de la catégorie ;
--   * contrôle d'accès par formule CÔTÉ SERVEUR (fonctions ci-dessous) ;
--   * tant que « Insights payant » est désactivé : tout est accessible en Bêta, sauf Business AI.
-- Ajouts uniquement : aucune donnée supprimée.
-- =====================================================================================

-- ---------------------------------------------------------------- Réglages
alter table public.insights_settings add column if not exists min_sellers integer not null default 3;
alter table public.insights_settings add column if not exists min_sales integer not null default 3;
alter table public.insights_settings add column if not exists min_views integer not null default 20;
alter table public.insights_settings add column if not exists min_searches integer not null default 3;
alter table public.insights_settings add column if not exists trend_min_volume integer not null default 10;
alter table public.insights_settings add column if not exists comp_low integer not null default 3;     -- moins de 3 vendeurs : concurrence faible
alter table public.insights_settings add column if not exists comp_high integer not null default 10;   -- 10 vendeurs et plus : élevée
alter table public.insights_settings add column if not exists weights jsonb not null default '{"search":0.3,"views":0.2,"sales":0.2,"growth":0.15,"competition":0.15}';
alter table public.insights_settings add column if not exists paid_enabled boolean not null default false;
alter table public.insights_settings add column if not exists claim_days integer not null default 15;  -- délai de réclamation avant vente définitive
alter table public.insights_settings add column if not exists ai_quota integer not null default 100;
alter table public.insights_settings add column if not exists ai_rate_per_min integer not null default 4;
alter table public.insights_settings add column if not exists ai_price_in_per_m numeric not null default 0;   -- FCFA par million de jetons (0 = palier gratuit)
alter table public.insights_settings add column if not exists ai_price_out_per_m numeric not null default 0;
alter table public.insights_settings add column if not exists ai_cost_alert_pct integer not null default 50;

-- ---------------------------------------------------------------- Formules (distinctes de Prime)
create table if not exists public.insights_plans (
  code text primary key check (code in ('free', 'pro', 'business')),
  name text not null,
  price_fcfa integer not null default 0,
  history_days integer,             -- null = historique complet
  description text,
  sort integer not null default 0,
  updated_at timestamptz not null default now()
);
insert into public.insights_plans (code, name, price_fcfa, history_days, description, sort) values
  ('free', 'FREE', 0, 7, 'Aperçu des meilleures ventes, des recherches et des tendances sur 7 jours.', 1),
  ('pro', 'PRO', 1500, 90, 'Toutes les statistiques du marché sur 90 jours : recherches introuvables, visites, concurrence, opportunités.', 2),
  ('business', 'BUSINESS', 3000, null, 'Tout PRO, historique complet et Amachia Business AI.', 3)
on conflict (code) do nothing;

create table if not exists public.seller_insights_subscriptions (
  id uuid primary key default gen_random_uuid(),
  seller_id uuid not null references public.sellers(id),
  plan_code text not null references public.insights_plans(code),
  starts_at timestamptz not null default now(),
  expires_at timestamptz not null,
  status text not null default 'active',    -- active | expired | cancelled | refunded
  amount_fcfa integer not null default 0,
  payment_method text,                      -- orange_money | mtn_momo | cash | gratuit
  payment_ref text,
  activated_by uuid,
  note text,
  reminded_at timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists seller_insights_subs_seller on public.seller_insights_subscriptions(seller_id, status, expires_at);

-- ---------------------------------------------------------------- Résumés du marché
create table if not exists public.agg_sales_daily (
  day date not null,
  product_id uuid not null,
  ref_id uuid,
  category_slug text,
  seller_id uuid,
  city text not null default '',
  units integer not null,
  revenue bigint not null,
  orders integer not null,
  primary key (day, product_id, city)
);
create index if not exists agg_sales_daily_cat on public.agg_sales_daily(category_slug, day);
create table if not exists public.agg_offer_daily (
  day date not null,
  ref_id uuid not null,
  category_slug text,
  sellers integer not null,
  offers integer not null,
  min_price integer, median_price integer, max_price integer,
  primary key (day, ref_id)
);

-- ---------------------------------------------------------------- Business AI : historique, usage, cache
create table if not exists public.insights_ai_messages (
  id uuid primary key default gen_random_uuid(),
  seller_id uuid not null references public.sellers(id),
  conversation_id uuid not null,
  role text not null check (role in ('user', 'assistant')),
  content text not null,
  data jsonb,
  created_at timestamptz not null default now()
);
create index if not exists insights_ai_messages_seller on public.insights_ai_messages(seller_id, created_at desc);
create table if not exists public.insights_ai_usage (
  seller_id uuid not null references public.sellers(id),
  month date not null,
  questions integer not null default 0,
  tokens_in bigint not null default 0,
  tokens_out bigint not null default 0,
  cost_fcfa numeric not null default 0,
  primary key (seller_id, month)
);
create table if not exists public.insights_ai_cache (
  key text primary key,
  answer jsonb not null,
  created_at timestamptz not null default now()
);

do $$
declare t text;
begin
  foreach t in array array['insights_plans','seller_insights_subscriptions','agg_sales_daily','agg_offer_daily','insights_ai_messages','insights_ai_usage','insights_ai_cache'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists "admin lecture" on public.%I', t);
    execute format('create policy "admin lecture" on public.%I for select using (public.is_admin())', t);
    execute format('revoke insert, update, delete on public.%I from anon, authenticated', t);
  end loop;
end $$;
drop policy if exists "formules publiques" on public.insights_plans;
create policy "formules publiques" on public.insights_plans for select using (true);
-- le vendeur lit seulement ses propres conversations et abonnements
drop policy if exists "vendeur : ses conversations" on public.insights_ai_messages;
create policy "vendeur : ses conversations" on public.insights_ai_messages for select using (seller_id in (select my_seller_ids()));
drop policy if exists "vendeur : ses abonnements" on public.seller_insights_subscriptions;
create policy "vendeur : ses abonnements" on public.seller_insights_subscriptions for select using (seller_id in (select my_seller_ids()));

-- ---------------------------------------------------------------- Calcul des résumés du marché
create or replace function public.insights_rollup_market(_days integer default 20) returns void
language plpgsql security definer set search_path to 'public' as $$
declare st insights_settings; d0 date := (now() at time zone 'Africa/Douala')::date;
begin
  select * into st from insights_settings where id = 1;
  -- vente définitive : livrée, commande non annulée, ligne non remplacée, délai de réclamation écoulé, non remboursée.
  -- Les ventes transférées à un autre vendeur comptent pour le vendeur final (la ligne remplacée est exclue).
  delete from agg_sales_daily where day >= d0 - greatest(_days, 1);
  insert into agg_sales_daily (day, product_id, ref_id, category_slug, seller_id, city, units, revenue, orders)
  select (oi.delivered_at at time zone 'Africa/Douala')::date, oi.product_id, max(p.ref_id::text)::uuid, max(p.category_slug), max(oi.seller_id::text)::uuid,
    coalesce(o.city, ''), sum(oi.quantity), sum(oi.unit_price_fcfa * oi.quantity - oi.discount_fcfa), count(distinct o.id)
  from order_items oi join orders o on o.id = oi.order_id left join products p on p.id = oi.product_id
  where oi.seller_status = 'delivered' and not oi.superseded and o.status <> 'Annulée'
    and oi.delivered_at is not null and oi.delivered_at <= now() - make_interval(days => st.claim_days)
    and (oi.delivered_at at time zone 'Africa/Douala')::date >= d0 - greatest(_days, 1)
    and not exists (select 1 from return_requests r where r.order_item_id = oi.id and r.status = 'refunded')
  group by 1, oi.product_id, coalesce(o.city, '');

  -- offres en ligne (photo du jour) : vendeurs, offres et fourchette de prix par produit de référence
  delete from agg_offer_daily where day = d0;
  insert into agg_offer_daily (day, ref_id, category_slug, sellers, offers, min_price, median_price, max_price)
  select d0, p.ref_id, max(p.category_slug), count(distinct p.seller_id), count(*), min(p.price_fcfa),
    (percentile_cont(0.5) within group (order by p.price_fcfa))::int, max(p.price_fcfa)
  from products p join sellers s on s.id = p.seller_id
  where p.is_published and s.is_active and p.ref_id is not null
  group by p.ref_id;
end $$;

create or replace function public.insights_rollup(_days integer default 2) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare st insights_settings; d date; ps int := 0; pv int := 0;
begin
  select * into st from insights_settings where id = 1;
  for d in select generate_series((now() at time zone 'Africa/Douala')::date - greatest(_days, 1) + 1, (now() at time zone 'Africa/Douala')::date, interval '1 day')::date loop
    delete from agg_search_daily where day = d;
    insert into agg_search_daily (day, canonical, city, searches, sessions, zero_results, low_results, clicks)
    select d, canonical, coalesce(city, ''), count(*), count(distinct session_id),
      count(*) filter (where results = 0), count(*) filter (where results between 1 and 2), count(*) filter (where clicked_product_id is not null)
    from search_events where not is_bot and (created_at at time zone 'Africa/Douala')::date = d
    group by canonical, coalesce(city, '');
    delete from agg_view_daily where day = d;
    insert into agg_view_daily (day, product_id, ref_id, category_slug, seller_id, city, views, sessions, from_search)
    select d, product_id, max(ref_id::text)::uuid, max(category_slug), max(seller_id::text)::uuid, coalesce(city, ''),
      count(*), count(distinct session_id), count(*) filter (where source = 'search')
    from product_view_events where not is_bot and (created_at at time zone 'Africa/Douala')::date = d
    group by product_id, coalesce(city, '');
  end loop;
  perform insights_rollup_market(greatest(_days, st.claim_days + 5));
  delete from search_events where created_at < now() - make_interval(months => st.retention_months);
  get diagnostics ps = row_count;
  delete from product_view_events where created_at < now() - make_interval(months => st.retention_months);
  get diagnostics pv = row_count;
  insert into insights_rollup_log (days, purged_searches, purged_views) values (_days, ps, pv);
  return jsonb_build_object('days', _days, 'purged_searches', ps, 'purged_views', pv);
end $$;

-- ---------------------------------------------------------------- Contexte du vendeur connecté (formule effective)
create or replace function public.insights_ctx() returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare sid uuid; st insights_settings; sub seller_insights_subscriptions; plan text; eff text; hist int;
begin
  select id into sid from sellers where id in (select my_seller_ids()) order by created_at limit 1;
  if sid is null then raise exception 'Réservé aux vendeurs Amachia.' using errcode = '42501'; end if;
  select * into st from insights_settings where id = 1;
  select * into sub from seller_insights_subscriptions where seller_id = sid and status = 'active' and starts_at <= now() and expires_at > now()
    order by case plan_code when 'business' then 0 when 'pro' then 1 else 2 end limit 1;
  plan := coalesce(sub.plan_code, 'free');
  -- Bêta (Insights payant désactivé) : tout est ouvert sauf Business AI
  eff := case when not st.paid_enabled and plan = 'free' then 'pro' else plan end;
  select history_days into hist from insights_plans where code = eff;
  return jsonb_build_object('seller_id', sid, 'plan', plan, 'effective', eff, 'beta', not st.paid_enabled,
    'history_days', coalesce(hist, 3650), 'ai', plan = 'business', 'expires_at', sub.expires_at,
    'min_sellers', st.min_sellers, 'updated_at', (select max(ran_at) from insights_rollup_log));
end $$;

-- fourchette d'un nombre (chiffres des autres vendeurs jamais exacts au niveau produit)
create or replace function public.insights_range(_n numeric) returns text
language sql immutable as $$
  select case when _n is null or _n <= 0 then '0' when _n < 5 then '1 à 4' when _n < 10 then '5 à 9' when _n < 50 then '10 à 49'
    when _n < 100 then '50 à 99' when _n < 500 then '100 à 499' else '500 et plus' end
$$;
create or replace function public.insights_growth(_cur numeric, _prev numeric) returns numeric
language sql immutable as $$
  select case when coalesce(_prev, 0) = 0 then null else round(100.0 * (_cur - _prev) / _prev) end
$$;

-- ---------------------------------------------------------------- Lectures (toutes par les résumés, toutes contrôlées)
-- Paramètres communs : _days (période), _category (slug ou null), _city ('Douala', 'Yaoundé', 'autres' ou null)
create or replace function public.insights_period(_ctx jsonb, _days integer) returns integer
language sql immutable as $$ select least(greatest(coalesce(_days, 30), 1), (_ctx->>'history_days')::int) $$;

create or replace function public.insights_city_ok(_c text, _filter text) returns boolean
language sql immutable as $$
  select _filter is null or _filter = '' or (_filter = 'autres' and coalesce(_c, '') not in ('Douala', 'Yaoundé'))
      or lower(coalesce(_c, '')) = lower(_filter)
$$;

-- A. Meilleures ventes
create or replace function public.insights_top_sales(_days integer default 30, _category text default null, _city text default null) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare ctx jsonb := insights_ctx(); st insights_settings; d int; lim int; d0 date := (now() at time zone 'Africa/Douala')::date;
begin
  select * into st from insights_settings where id = 1;
  d := insights_period(ctx, _days);
  lim := case when ctx->>'effective' = 'free' then 10 else 50 end;
  return jsonb_build_object('ctx', ctx, 'days', d, 'limited', ctx->>'effective' = 'free',
    'categories', (select coalesce(jsonb_agg(x order by (x->>'units')::int desc), '[]'::jsonb) from (
      select jsonb_build_object('category', c.slug, 'name', c.name, 'units', sum(a.units) filter (where a.day > d0 - d),
        'revenue', sum(a.revenue) filter (where a.day > d0 - d),
        'growth', insights_growth(sum(a.units) filter (where a.day > d0 - d), sum(a.units) filter (where a.day <= d0 - d))) x
      from agg_sales_daily a join categories c on c.slug = a.category_slug
      where a.day > d0 - 2 * d and insights_city_ok(a.city, _city) and (_category is null or a.category_slug = _category)
      group by c.slug, c.name
      having count(distinct a.seller_id) filter (where a.day > d0 - d) >= st.min_sellers and sum(a.units) filter (where a.day > d0 - d) >= st.min_sales) q),
    'products', (select coalesce(jsonb_agg(x - '_u' order by (x->>'_u')::int desc), '[]'::jsonb) from (
      select jsonb_build_object('ref_id', r.id, 'title', r.title, 'category', r.category_slug,
        'image', (select v from products p, jsonb_array_elements_text(coalesce(p.images, '[]'::jsonb)) v where p.ref_id = r.id and v ~ '^https?://' limit 1),
        'units_range', insights_range(sum(a.units) filter (where a.day > d0 - d)), '_u', sum(a.units) filter (where a.day > d0 - d),
        'growth', insights_growth(sum(a.units) filter (where a.day > d0 - d), sum(a.units) filter (where a.day <= d0 - d))) x
      from agg_sales_daily a join catalog_refs r on r.id = a.ref_id
      where a.day > d0 - 2 * d and insights_city_ok(a.city, _city) and (_category is null or a.category_slug = _category)
      group by r.id, r.title, r.category_slug
      having count(distinct a.seller_id) filter (where a.day > d0 - d) >= st.min_sellers and sum(a.units) filter (where a.day > d0 - d) >= st.min_sales
      order by sum(a.units) filter (where a.day > d0 - d) desc limit lim) q));
end $$;

-- B. Recherches (les termes recherchés ne concernent aucun vendeur en particulier)
create or replace function public.insights_searches(_days integer default 30, _category text default null, _city text default null) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare ctx jsonb := insights_ctx(); st insights_settings; d int; free boolean; d0 date := (now() at time zone 'Africa/Douala')::date;
begin
  select * into st from insights_settings where id = 1;
  d := insights_period(ctx, _days); free := ctx->>'effective' = 'free';
  return jsonb_build_object('ctx', ctx, 'days', d, 'limited', free,
    'top', (select coalesce(jsonb_agg(x order by (x->>'searches')::int desc), '[]'::jsonb) from (
      select jsonb_build_object('term', canonical, 'searches', sum(searches) filter (where day > d0 - d),
        'growth', insights_growth(sum(searches) filter (where day > d0 - d), sum(searches) filter (where day <= d0 - d)),
        'found_rate', round(100.0 * (sum(searches) filter (where day > d0 - d) - sum(zero_results) filter (where day > d0 - d)) / nullif(sum(searches) filter (where day > d0 - d), 0))) x
      from agg_search_daily where day > d0 - 2 * d and insights_city_ok(city, _city)
      group by canonical having sum(searches) filter (where day > d0 - d) >= st.min_searches
      order by sum(searches) filter (where day > d0 - d) desc limit case when free then 5 else 50 end) q),
    'unmet', case when free then null else (select coalesce(jsonb_agg(x order by (x->>'searches')::int desc), '[]'::jsonb) from (
      select jsonb_build_object('term', canonical, 'searches', sum(searches), 'zero', sum(zero_results), 'low', sum(low_results)) x
      from agg_search_daily where day > d0 - d and insights_city_ok(city, _city)
      group by canonical having sum(searches) >= st.min_searches and sum(zero_results + low_results) * 2 >= sum(searches)
      order by sum(searches) desc limit 30) q) end);
end $$;

-- C. Visites (PRO)
create or replace function public.insights_views(_days integer default 30, _category text default null, _city text default null) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare ctx jsonb := insights_ctx(); st insights_settings; d int; d0 date := (now() at time zone 'Africa/Douala')::date;
begin
  if ctx->>'effective' = 'free' then return jsonb_build_object('ctx', ctx, 'locked', true, 'plan_needed', 'pro'); end if;
  select * into st from insights_settings where id = 1;
  d := insights_period(ctx, _days);
  return jsonb_build_object('ctx', ctx, 'days', d,
    'categories', (select coalesce(jsonb_agg(x order by (x->>'views')::int desc), '[]'::jsonb) from (
      select jsonb_build_object('category', c.slug, 'name', c.name, 'views', sum(v.views) filter (where v.day > d0 - d),
        'growth', insights_growth(sum(v.views) filter (where v.day > d0 - d), sum(v.views) filter (where v.day <= d0 - d)),
        'conversion', case when sum(v.views) filter (where v.day > d0 - d) >= st.min_views then
          round(100.0 * coalesce((select sum(s.units) from agg_sales_daily s where s.category_slug = c.slug and s.day > d0 - d and insights_city_ok(s.city, _city)), 0)
            / sum(v.views) filter (where v.day > d0 - d), 1) end) x
      from agg_view_daily v join categories c on c.slug = v.category_slug
      where v.day > d0 - 2 * d and insights_city_ok(v.city, _city) and (_category is null or v.category_slug = _category)
      group by c.slug, c.name having count(distinct v.seller_id) filter (where v.day > d0 - d) >= st.min_sellers) q),
    'products', (select coalesce(jsonb_agg(x - '_v' order by (x->>'_v')::int desc), '[]'::jsonb) from (
      select jsonb_build_object('ref_id', r.id, 'title', r.title, 'category', r.category_slug, 'views_range', insights_range(sum(v.views) filter (where v.day > d0 - d)),
        '_v', sum(v.views) filter (where v.day > d0 - d),
        'growth', insights_growth(sum(v.views) filter (where v.day > d0 - d), sum(v.views) filter (where v.day <= d0 - d))) x
      from agg_view_daily v join catalog_refs r on r.id = v.ref_id
      where v.day > d0 - 2 * d and insights_city_ok(v.city, _city) and (_category is null or v.category_slug = _category)
      group by r.id, r.title, r.category_slug
      having count(distinct v.seller_id) filter (where v.day > d0 - d) >= st.min_sellers and sum(v.views) filter (where v.day > d0 - d) >= st.min_views
      order by sum(v.views) filter (where v.day > d0 - d) desc limit 50) q));
end $$;

-- D. Tendances (volume minimum pour éviter les faux signaux)
create or replace function public.insights_trends(_days integer default 30, _category text default null, _city text default null) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare ctx jsonb := insights_ctx(); st insights_settings; d int; lim int; d0 date := (now() at time zone 'Africa/Douala')::date;
begin
  select * into st from insights_settings where id = 1;
  d := insights_period(ctx, _days); lim := case when ctx->>'effective' = 'free' then 3 else 20 end;
  return jsonb_build_object('ctx', ctx, 'days', d, 'limited', ctx->>'effective' = 'free',
    'terms', (select coalesce(jsonb_agg(x order by (x->>'growth')::numeric desc), '[]'::jsonb) from (
      select jsonb_build_object('term', canonical, 'current', sum(searches) filter (where day > d0 - d), 'previous', sum(searches) filter (where day <= d0 - d),
        'growth', insights_growth(sum(searches) filter (where day > d0 - d), sum(searches) filter (where day <= d0 - d))) x
      from agg_search_daily where day > d0 - 2 * d and insights_city_ok(city, _city)
      group by canonical
      having coalesce(sum(searches) filter (where day > d0 - d), 0) + coalesce(sum(searches) filter (where day <= d0 - d), 0) >= st.trend_min_volume
        and coalesce(sum(searches) filter (where day <= d0 - d), 0) > 0 and sum(searches) filter (where day > d0 - d) > sum(searches) filter (where day <= d0 - d)
      order by insights_growth(sum(searches) filter (where day > d0 - d), sum(searches) filter (where day <= d0 - d)) desc limit lim) q),
    'categories', (select coalesce(jsonb_agg(x order by (x->>'growth')::numeric desc), '[]'::jsonb) from (
      select jsonb_build_object('category', c.slug, 'name', c.name,
        'growth', insights_growth(sum(v.views) filter (where v.day > d0 - d), sum(v.views) filter (where v.day <= d0 - d))) x
      from agg_view_daily v join categories c on c.slug = v.category_slug
      where v.day > d0 - 2 * d and insights_city_ok(v.city, _city) and (_category is null or v.category_slug = _category)
      group by c.slug, c.name
      having count(distinct v.seller_id) >= st.min_sellers and sum(v.views) >= st.trend_min_volume
        and coalesce(sum(v.views) filter (where v.day <= d0 - d), 0) > 0 and sum(v.views) filter (where v.day > d0 - d) > sum(v.views) filter (where v.day <= d0 - d)
      order by insights_growth(sum(v.views) filter (where v.day > d0 - d), sum(v.views) filter (where v.day <= d0 - d)) desc limit lim) q));
end $$;

-- E. Concurrence (PRO)
create or replace function public.insights_competition(_category text default null) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare ctx jsonb := insights_ctx(); st insights_settings; dl date;
begin
  if ctx->>'effective' = 'free' then return jsonb_build_object('ctx', ctx, 'locked', true, 'plan_needed', 'pro'); end if;
  select * into st from insights_settings where id = 1;
  select max(day) into dl from agg_offer_daily;
  return jsonb_build_object('ctx', ctx, 'day', dl,
    'categories', (select coalesce(jsonb_agg(x order by (x->>'sellers')::int), '[]'::jsonb) from (
      select jsonb_build_object('category', c.slug, 'name', c.name, 'sellers', count(distinct p.seller_id), 'offers', count(*),
        'level', case when count(distinct p.seller_id) < st.comp_low then 'faible' when count(distinct p.seller_id) < st.comp_high then 'moyen' else 'élevé' end,
        'price', case when count(distinct p.seller_id) >= st.min_sellers then jsonb_build_object('min', min(p.price_fcfa),
          'median', (percentile_cont(0.5) within group (order by p.price_fcfa))::int, 'max', max(p.price_fcfa)) end) x
      from products p join sellers s on s.id = p.seller_id join categories c on c.slug = p.category_slug
      where p.is_published and s.is_active and (_category is null or p.category_slug = _category)
      group by c.slug, c.name) q),
    'products', (select coalesce(jsonb_agg(x order by (x->>'sellers')::int desc), '[]'::jsonb) from (
      select jsonb_build_object('ref_id', r.id, 'title', r.title, 'category', o.category_slug, 'sellers', o.sellers, 'offers', o.offers,
        'price', case when o.sellers >= st.min_sellers then jsonb_build_object('min', o.min_price, 'median', o.median_price, 'max', o.max_price) end) x
      from agg_offer_daily o join catalog_refs r on r.id = o.ref_id
      where o.day = dl and o.sellers >= 2 and (_category is null or o.category_slug = _category) limit 50) q));
end $$;

-- F. Opportunités (PRO) : demande forte + concurrence faible, poids réglables dans l'admin
create or replace function public.insights_opportunities(_days integer default 30, _category text default null, _city text default null) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare ctx jsonb := insights_ctx(); st insights_settings; d int; w jsonb; d0 date := (now() at time zone 'Africa/Douala')::date;
begin
  if ctx->>'effective' = 'free' then return jsonb_build_object('ctx', ctx, 'locked', true, 'plan_needed', 'pro'); end if;
  select * into st from insights_settings where id = 1;
  d := insights_period(ctx, _days); w := st.weights;
  return jsonb_build_object('ctx', ctx, 'days', d, 'weights', w,
    'items', (select coalesce(jsonb_agg(x order by (x->>'score')::numeric desc), '[]'::jsonb) from (
      with t as (
        select canonical term, sum(searches) filter (where day > d0 - d) cur, coalesce(sum(searches) filter (where day <= d0 - d), 0) prev,
          sum(zero_results + low_results) filter (where day > d0 - d) weak
        from agg_search_daily where day > d0 - 2 * d and insights_city_ok(city, _city)
        group by canonical having sum(searches) filter (where day > d0 - d) >= st.min_searches),
      m as (select greatest(max(cur), 1) mx from t)
      select jsonb_build_object('kind', 'search', 'term', t.term, 'searches', t.cur,
        'growth', insights_growth(t.cur, t.prev),
        'competition', case when t.weak * 2 >= t.cur then 'faible' else 'à vérifier' end,
        'score', round(100 * ((w->>'search')::numeric * t.cur / m.mx
          + (w->>'growth')::numeric * least(greatest(coalesce(insights_growth(t.cur, t.prev), 0), 0), 100) / 100
          + (w->>'competition')::numeric * (t.weak::numeric / greatest(t.cur, 1)))),
        'why', concat_ws(', ', format('Recherché %s fois en %s jours', t.cur, d),
          case when t.weak * 2 >= t.cur then 'très peu ou pas de produits proposés' end,
          case when insights_growth(t.cur, t.prev) > 0 then format('demande en hausse de %s %%', insights_growth(t.cur, t.prev)) end)) x
      from t, m
      union all
      select jsonb_build_object('kind', 'category', 'category', c.slug, 'name', c.name, 'sellers', s.sellers,
        'competition', case when s.sellers < st.comp_low then 'faible' when s.sellers < st.comp_high then 'moyen' else 'élevé' end,
        'growth', insights_growth(v.cur, v.prev),
        'score', round(100 * ((w->>'views')::numeric * v.cur / greatest(max(v.cur) over (), 1)
          + (w->>'sales')::numeric * coalesce(sa.units, 0) / greatest(max(coalesce(sa.units, 0)) over (), 1)
          + (w->>'growth')::numeric * least(greatest(coalesce(insights_growth(v.cur, v.prev), 0), 0), 100) / 100
          + (w->>'competition')::numeric / (1 + s.sellers))),
        'why', concat_ws(', ', format('Catégorie consultée (%s)', insights_range(v.cur) || ' visites'), format('%s vendeur%s', s.sellers, case when s.sellers > 1 then 's' else '' end),
          case when insights_growth(v.cur, v.prev) > 0 then format('intérêt en hausse de %s %%', insights_growth(v.cur, v.prev)) end)) x
      from (select category_slug, sum(views) filter (where day > d0 - d) cur, coalesce(sum(views) filter (where day <= d0 - d), 0) prev, count(distinct seller_id) vs
            from agg_view_daily where day > d0 - 2 * d and insights_city_ok(city, _city) group by category_slug) v
      join categories c on c.slug = v.category_slug
      join (select category_slug, count(distinct seller_id) sellers from products where is_published group by category_slug) s on s.category_slug = v.category_slug
      left join (select category_slug, sum(units) units from agg_sales_daily where day > d0 - d group by category_slug) sa on sa.category_slug = v.category_slug
      where v.vs >= st.min_sellers and v.cur >= st.min_views and (_category is null or v.category_slug = _category)
      limit 40) q));
end $$;

-- Ma boutique (gratuit pour tous) : chiffres exacts du vendeur connecté + position de prix
create or replace function public.insights_my_shop(_days integer default 30) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare ctx jsonb := insights_ctx(); st insights_settings; sid uuid; d int := least(greatest(coalesce(_days, 30), 1), 3650); d0 date := (now() at time zone 'Africa/Douala')::date;
begin
  select * into st from insights_settings where id = 1;
  sid := (ctx->>'seller_id')::uuid;
  return jsonb_build_object('ctx', ctx, 'days', d,
    'sales', (select jsonb_build_object('units', coalesce(sum(units), 0), 'revenue', coalesce(sum(revenue), 0), 'orders', coalesce(sum(orders), 0)) from agg_sales_daily where seller_id = sid and day > d0 - d),
    'views', (select coalesce(sum(views), 0) from agg_view_daily where seller_id = sid and day > d0 - d),
    'products', (select coalesce(jsonb_agg(x), '[]'::jsonb) from (
      select jsonb_build_object('title', p.title, 'price', p.price_fcfa, 'category', c.name,
        'position', case when cs.n >= st.min_sellers then
          case when p.price_fcfa <= cs.q1 then 'dans la fourchette basse' when p.price_fcfa >= cs.q3 then 'dans la fourchette haute' else 'dans la moyenne' end end) x
      from products p left join categories c on c.slug = p.category_slug
      left join lateral (select count(distinct p2.seller_id) n, percentile_cont(0.25) within group (order by p2.price_fcfa) q1, percentile_cont(0.75) within group (order by p2.price_fcfa) q3
                         from products p2 where p2.is_published and p2.subcategory_slug = p.subcategory_slug) cs on true
      where p.seller_id = sid and p.is_published limit 50) q));
end $$;

-- Accueil : les trois questions
create or replace function public.insights_overview(_days integer default 30, _category text default null, _city text default null) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare ctx jsonb := insights_ctx(); s jsonb; v jsonb; o jsonb;
begin
  s := insights_searches(_days, _category, _city);
  v := insights_top_sales(_days, _category, _city);
  o := insights_opportunities(_days, _category, _city);
  return jsonb_build_object('ctx', ctx, 'days', s->'days',
    'searched', coalesce(s->'top', '[]'::jsonb), 'unmet', s->'unmet',
    'sold', jsonb_build_object('categories', v->'categories', 'products', v->'products'),
    'opportunities', case when o ? 'locked' then null else (select coalesce(jsonb_agg(e), '[]'::jsonb) from (select e from jsonb_array_elements(o->'items') e order by (e->>'score')::numeric desc limit 3) q) end,
    'opportunities_locked', o ? 'locked');
end $$;

-- ---------------------------------------------------------------- Formule du vendeur
create or replace function public.insights_my_plan() returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare ctx jsonb := insights_ctx(); sid uuid := (ctx->>'seller_id')::uuid; st insights_settings;
begin
  select * into st from insights_settings where id = 1;
  return jsonb_build_object('ctx', ctx,
    'plans', (select jsonb_agg(to_jsonb(p) order by p.sort) from insights_plans p),
    'history', (select coalesce(jsonb_agg(jsonb_build_object('plan', plan_code, 'starts_at', starts_at, 'expires_at', expires_at, 'status', status,
        'amount', amount_fcfa, 'method', payment_method, 'ref', payment_ref) order by created_at desc), '[]'::jsonb) from seller_insights_subscriptions where seller_id = sid),
    'ai', jsonb_build_object('quota', st.ai_quota, 'used', coalesce((select questions from insights_ai_usage where seller_id = sid and month = date_trunc('month', now())::date), 0)));
end $$;

-- ---------------------------------------------------------------- Business AI (appelé par la fonction serveur avec le jeton du vendeur)
create or replace function public.insights_ai_begin() returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare ctx jsonb := insights_ctx(); sid uuid := (ctx->>'seller_id')::uuid; st insights_settings; used int; recent int;
begin
  if not (ctx->>'ai')::boolean then return jsonb_build_object('ok', false, 'reason', 'plan', 'message', 'Amachia Business AI est réservé à la formule BUSINESS.'); end if;
  select * into st from insights_settings where id = 1;
  select coalesce(questions, 0) into used from insights_ai_usage where seller_id = sid and month = date_trunc('month', now())::date;
  if coalesce(used, 0) >= st.ai_quota then return jsonb_build_object('ok', false, 'reason', 'quota', 'message', format('Quota du mois atteint (%s questions).', st.ai_quota)); end if;
  select count(*) into recent from insights_ai_messages where seller_id = sid and role = 'user' and created_at > now() - interval '1 minute';
  if recent >= st.ai_rate_per_min then return jsonb_build_object('ok', false, 'reason', 'rate', 'message', 'Trop de questions en une minute : patientez un instant.'); end if;
  return jsonb_build_object('ok', true, 'seller_id', sid, 'used', coalesce(used, 0), 'quota', st.ai_quota, 'updated_at', ctx->>'updated_at');
end $$;

create or replace function public.insights_ai_record(_conversation uuid, _question text, _answer text, _data jsonb, _tokens_in integer, _tokens_out integer, _cached boolean default false) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare ctx jsonb := insights_ctx(); sid uuid := (ctx->>'seller_id')::uuid; st insights_settings; cost numeric;
begin
  if not (ctx->>'ai')::boolean then raise exception 'Réservé à la formule BUSINESS.' using errcode = '42501'; end if;
  select * into st from insights_settings where id = 1;
  cost := case when _cached then 0 else (coalesce(_tokens_in, 0) * st.ai_price_in_per_m + coalesce(_tokens_out, 0) * st.ai_price_out_per_m) / 1000000.0 end;
  insert into insights_ai_messages (seller_id, conversation_id, role, content) values (sid, _conversation, 'user', left(_question, 2000));
  insert into insights_ai_messages (seller_id, conversation_id, role, content, data) values (sid, _conversation, 'assistant', left(_answer, 8000), _data);
  insert into insights_ai_usage (seller_id, month, questions, tokens_in, tokens_out, cost_fcfa)
  values (sid, date_trunc('month', now())::date, 1, case when _cached then 0 else coalesce(_tokens_in, 0) end, case when _cached then 0 else coalesce(_tokens_out, 0) end, cost)
  on conflict (seller_id, month) do update set questions = insights_ai_usage.questions + 1, tokens_in = insights_ai_usage.tokens_in + excluded.tokens_in,
    tokens_out = insights_ai_usage.tokens_out + excluded.tokens_out, cost_fcfa = insights_ai_usage.cost_fcfa + excluded.cost_fcfa;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.insights_ai_cache_get(_key text) returns jsonb
language sql stable security definer set search_path to 'public' as $$
  select answer from insights_ai_cache where key = _key and created_at > now() - interval '12 hours';
$$;
create or replace function public.insights_ai_cache_put(_key text, _answer jsonb) returns void
language sql security definer set search_path to 'public' as $$
  insert into insights_ai_cache (key, answer) values (_key, _answer) on conflict (key) do update set answer = excluded.answer, created_at = now();
$$;

create or replace function public.insights_ai_clear(_conversation uuid default null) returns void
language plpgsql security definer set search_path to 'public' as $$
declare sid uuid := (insights_ctx()->>'seller_id')::uuid;
begin
  -- effacer son propre historique de conversation (demande explicite du vendeur)
  delete from insights_ai_messages where seller_id = sid and (_conversation is null or conversation_id = _conversation);
end $$;

-- ---------------------------------------------------------------- Abonnements : expiration et rappel
create or replace function public.insights_subscriptions_tick() returns void
language plpgsql security definer set search_path to 'public' as $$
declare x record;
begin
  update seller_insights_subscriptions set status = 'expired' where status = 'active' and expires_at <= now();
  for x in select s.id, s.plan_code, s.expires_at, se.owner_id from seller_insights_subscriptions s join sellers se on se.id = s.seller_id
           where s.status = 'active' and s.reminded_at is null and s.expires_at between now() and now() + interval '3 days' loop
    update seller_insights_subscriptions set reminded_at = now() where id = x.id;
    perform notify_seller(x.owner_id, 'insights', 'Votre formule Insights arrive à échéance',
      format('Votre formule %s se termine le %s. Sans renouvellement, vous repasserez automatiquement à FREE.', upper(x.plan_code),
        to_char(x.expires_at at time zone 'Africa/Douala', 'DD/MM/YYYY')), '/dashboard/insights?tab=formule');
  end loop;
end $$;

-- ---------------------------------------------------------------- Admin
create or replace function public.admin_insights_overview() returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare st insights_settings;
begin
  perform admin_guard('admin_insights_overview');
  select * into st from insights_settings where id = 1;
  return jsonb_build_object('settings', to_jsonb(st),
    'plans', (select jsonb_agg(to_jsonb(p) order by p.sort) from insights_plans p),
    'subscribers', (select coalesce(jsonb_object_agg(plan_code, n), '{}'::jsonb) from (select plan_code, count(distinct seller_id) n from seller_insights_subscriptions
        where status = 'active' and expires_at > now() group by plan_code) q),
    'revenue', jsonb_build_object('month', (select coalesce(sum(amount_fcfa), 0) from seller_insights_subscriptions where created_at > date_trunc('month', now()) and status in ('active', 'expired')),
      'total', (select coalesce(sum(amount_fcfa), 0) from seller_insights_subscriptions where status in ('active', 'expired'))),
    'ai', jsonb_build_object('questions', (select coalesce(sum(questions), 0) from insights_ai_usage where month = date_trunc('month', now())::date),
      'cost', (select coalesce(round(sum(cost_fcfa)), 0) from insights_ai_usage where month = date_trunc('month', now())::date),
      'alerts', (select coalesce(jsonb_agg(jsonb_build_object('seller', se.name, 'cost', round(u.cost_fcfa), 'questions', u.questions)), '[]'::jsonb)
        from insights_ai_usage u join sellers se on se.id = u.seller_id, insights_plans p
        where u.month = date_trunc('month', now())::date and p.code = 'business' and p.price_fcfa > 0
          and u.cost_fcfa > p.price_fcfa * st.ai_cost_alert_pct / 100.0)),
    'subscriptions', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'seller', se.name, 'seller_id', se.id, 'plan', s.plan_code, 'starts_at', s.starts_at,
        'expires_at', s.expires_at, 'status', s.status, 'amount', s.amount_fcfa, 'method', s.payment_method, 'ref', s.payment_ref, 'note', s.note) order by s.created_at desc), '[]'::jsonb)
      from seller_insights_subscriptions s join sellers se on se.id = s.seller_id),
    'sellers', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name) order by name), '[]'::jsonb) from sellers where is_active));
end $$;

create or replace function public.admin_save_insights_config(_settings jsonb default null, _plan jsonb default null) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
begin
  perform admin_guard('admin_save_insights_config');
  if _settings is not null then
    update insights_settings set
      min_sellers = greatest(2, coalesce((_settings->>'min_sellers')::int, min_sellers)),
      min_sales = greatest(1, coalesce((_settings->>'min_sales')::int, min_sales)),
      min_views = greatest(1, coalesce((_settings->>'min_views')::int, min_views)),
      min_searches = greatest(1, coalesce((_settings->>'min_searches')::int, min_searches)),
      trend_min_volume = greatest(1, coalesce((_settings->>'trend_min_volume')::int, trend_min_volume)),
      comp_low = greatest(1, coalesce((_settings->>'comp_low')::int, comp_low)),
      comp_high = greatest(2, coalesce((_settings->>'comp_high')::int, comp_high)),
      weights = coalesce(_settings->'weights', weights),
      paid_enabled = coalesce((_settings->>'paid_enabled')::boolean, paid_enabled),
      claim_days = greatest(0, coalesce((_settings->>'claim_days')::int, claim_days)),
      ai_quota = greatest(0, coalesce((_settings->>'ai_quota')::int, ai_quota)),
      ai_rate_per_min = greatest(1, coalesce((_settings->>'ai_rate_per_min')::int, ai_rate_per_min)),
      ai_price_in_per_m = greatest(0, coalesce((_settings->>'ai_price_in_per_m')::numeric, ai_price_in_per_m)),
      ai_price_out_per_m = greatest(0, coalesce((_settings->>'ai_price_out_per_m')::numeric, ai_price_out_per_m)),
      ai_cost_alert_pct = greatest(1, coalesce((_settings->>'ai_cost_alert_pct')::int, ai_cost_alert_pct)),
      updated_at = now() where id = 1;
  end if;
  if _plan is not null then
    update insights_plans set name = coalesce(_plan->>'name', name), price_fcfa = greatest(0, coalesce((_plan->>'price_fcfa')::int, price_fcfa)),
      history_days = case when _plan ? 'history_days' then nullif((_plan->>'history_days'), '')::int else history_days end,
      description = coalesce(_plan->>'description', description), updated_at = now()
    where code = _plan->>'code';
  end if;
  return admin_insights_overview();
end $$;

-- activation manuelle (aucun paiement en ligne n'est encore branché) : prolonge si une formule identique est en cours
create or replace function public.admin_save_insights_subscription(_seller uuid, _plan text, _months integer, _amount integer, _method text, _ref text, _note text default null) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare cur seller_insights_subscriptions; start timestamptz := now(); owner uuid;
begin
  perform admin_guard('admin_save_insights_subscription');
  if _plan not in ('pro', 'business') then raise exception 'Formule inconnue.'; end if;
  if coalesce(_months, 0) < 1 then raise exception 'Durée invalide.'; end if;
  select * into cur from seller_insights_subscriptions where seller_id = _seller and plan_code = _plan and status = 'active' and expires_at > now() order by expires_at desc limit 1;
  if cur.id is not null then start := cur.expires_at; end if;
  insert into seller_insights_subscriptions (seller_id, plan_code, starts_at, expires_at, amount_fcfa, payment_method, payment_ref, activated_by, note)
  values (_seller, _plan, start, start + make_interval(months => _months), greatest(0, coalesce(_amount, 0)), _method, nullif(btrim(_ref), ''), auth.uid(), _note);
  select owner_id into owner from sellers where id = _seller;
  perform notify_seller(owner, 'insights', 'Formule Insights activée', format('Votre formule %s est active jusqu''au %s.', upper(_plan),
    to_char((start + make_interval(months => _months)) at time zone 'Africa/Douala', 'DD/MM/YYYY')), '/dashboard/insights');
  return admin_insights_overview();
end $$;

create or replace function public.admin_update_insights_subscription(_id uuid, _status text, _note text default null) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
begin
  perform admin_guard('admin_update_insights_subscription');
  if _status not in ('cancelled', 'refunded', 'active') then raise exception 'Statut inconnu.'; end if;
  update seller_insights_subscriptions set status = _status, note = coalesce(_note, note),
    expires_at = case when _status in ('cancelled', 'refunded') and expires_at > now() then now() else expires_at end
  where id = _id;
  return admin_insights_overview();
end $$;

insert into public.admin_fn_sections (fn, sections) values
  ('admin_insights_overview', array['analytics', 'finance', 'vendeurs']), ('admin_save_insights_config', array['analytics', 'finance']),
  ('admin_save_insights_subscription', array['finance', 'vendeurs']), ('admin_update_insights_subscription', array['finance', 'vendeurs'])
on conflict (fn) do update set sections = excluded.sections;

-- ---------------------------------------------------------------- Droits + tâches planifiées
do $$
declare f text;
begin
  foreach f in array array['insights_rollup_market(integer)','insights_rollup(integer)','insights_subscriptions_tick()','insights_ai_cache_get(text)','insights_ai_cache_put(text,jsonb)'] loop
    execute format('revoke all on function public.%s from public, anon, authenticated', f);
  end loop;
  execute 'grant execute on function public.insights_ai_cache_get(text) to service_role';
  execute 'grant execute on function public.insights_ai_cache_put(text,jsonb) to service_role';
  foreach f in array array['insights_ctx()','insights_top_sales(integer,text,text)','insights_searches(integer,text,text)','insights_views(integer,text,text)',
    'insights_trends(integer,text,text)','insights_competition(text)','insights_opportunities(integer,text,text)','insights_my_shop(integer)',
    'insights_overview(integer,text,text)','insights_my_plan()','insights_ai_begin()','insights_ai_record(uuid,text,text,jsonb,integer,integer,boolean)',
    'insights_ai_clear(uuid)','admin_insights_overview()','admin_save_insights_config(jsonb,jsonb)',
    'admin_save_insights_subscription(uuid,text,integer,integer,text,text,text)','admin_update_insights_subscription(uuid,text,text)'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

do $$ begin
  perform cron.unschedule('insights-subscriptions') where exists (select 1 from cron.job where jobname = 'insights-subscriptions');
  perform cron.schedule('insights-subscriptions', '17 * * * *', 'select public.insights_subscriptions_tick()');
end $$;

-- premier calcul complet (90 jours de ventes réelles)
select public.insights_rollup_market(120);
