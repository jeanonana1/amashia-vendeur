-- =====================================================================================
-- Amachia Insights — Phase 1 : collecte des recherches et des visites de produits.
--   * écrites uniquement par la route serveur du site client (secret serveur « link_server »),
--     jamais directement depuis le navigateur ;
--   * anonymes : session aléatoire, aucun identifiant client ; données personnelles tapées dans la
--     recherche (téléphone, e-mail) jamais enregistrées ;
--   * robots, vendeur propriétaire et admins exclus ; une visite = 1 par session et par produit sur 30 min ;
--   * résumés quotidiens conservés sans limite, données brutes supprimées après la durée réglée (12 mois).
-- Ajouts uniquement : aucune donnée existante supprimée.
-- =====================================================================================

create table if not exists public.insights_settings (
  id integer primary key default 1 check (id = 1),
  collect_enabled boolean not null default true,
  retention_months integer not null default 12 check (retention_months between 1 and 60),
  view_dedup_min integer not null default 30,
  updated_at timestamptz not null default now()
);
insert into public.insights_settings (id) values (1) on conflict do nothing;

-- synonymes et variantes d'orthographe (gérés dans l'admin) : terme normalisé → terme de regroupement
create table if not exists public.search_synonyms (
  term text primary key,
  canonical text not null,
  created_at timestamptz not null default now()
);
insert into public.search_synonyms (term, canonical) values
  ('tel', 'telephone'), ('tele phone', 'telephone'), ('telephones', 'telephone'), ('smartphone', 'telephone'), ('smartphones', 'telephone'),
  ('portable', 'telephone'), ('vetement', 'vetements'), ('habit', 'vetements'), ('habits', 'vetements'),
  ('chaussure', 'chaussures'), ('basket', 'chaussures'), ('baskets', 'chaussures'),
  ('ecouteur', 'ecouteurs'), ('airpod', 'ecouteurs'), ('airpods', 'ecouteurs'),
  ('televiseur', 'television'), ('tv', 'television'), ('tele', 'television'),
  ('ordi', 'ordinateur'), ('pc', 'ordinateur'), ('laptop', 'ordinateur')
on conflict do nothing;

create table if not exists public.search_events (
  id bigserial primary key,
  created_at timestamptz not null default now(),
  session_id text not null,
  qid bigint,
  term_raw text not null,
  term_norm text not null,
  canonical text not null,
  results integer not null,
  category text,
  city text,
  device text,
  is_bot boolean not null default false,
  clicked_product_id uuid,
  clicked_pos integer,
  clicked_at timestamptz
);
create index if not exists search_events_day on public.search_events (created_at);
create index if not exists search_events_canonical on public.search_events (canonical, created_at);
create index if not exists search_events_session_qid on public.search_events (session_id, qid);

create table if not exists public.product_view_events (
  id bigserial primary key,
  created_at timestamptz not null default now(),
  session_id text not null,
  product_id uuid not null,
  ref_id uuid,
  category_slug text,
  seller_id uuid,
  source text,
  city text,
  device text,
  is_bot boolean not null default false
);
create index if not exists product_view_events_day on public.product_view_events (created_at);
create index if not exists product_view_events_dedup on public.product_view_events (session_id, product_id, created_at desc);

-- résumés quotidiens (conservés sans limite) — base des écrans Insights de la phase 2
create table if not exists public.agg_search_daily (
  day date not null,
  canonical text not null,
  city text not null default '',
  searches integer not null,
  sessions integer not null,
  zero_results integer not null,
  low_results integer not null,     -- 1 à 2 résultats
  clicks integer not null,
  primary key (day, canonical, city)
);
create table if not exists public.agg_view_daily (
  day date not null,
  product_id uuid not null,
  ref_id uuid,
  category_slug text,
  seller_id uuid,
  city text not null default '',
  views integer not null,
  sessions integer not null,
  from_search integer not null,
  primary key (day, product_id, city)
);
create table if not exists public.insights_rollup_log (
  id bigserial primary key,
  ran_at timestamptz not null default now(),
  days integer,
  purged_searches integer,
  purged_views integer
);

do $$
declare t text;
begin
  foreach t in array array['insights_settings','search_synonyms','search_events','product_view_events','agg_search_daily','agg_view_daily','insights_rollup_log'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists "admin lecture" on public.%I', t);
    execute format('create policy "admin lecture" on public.%I for select using (public.is_admin())', t);
    execute format('revoke insert, update, delete on public.%I from anon, authenticated', t);
  end loop;
end $$;

-- ---------------------------------------------------------------- Normalisation
create or replace function public.search_normalize(_t text) returns text
language sql immutable as $$
  select btrim(regexp_replace(regexp_replace(lower(translate(coalesce(_t, ''),
    'àâäáãåçéèêëíìîïñóòôöõúùûüýÿÀÂÄÁÃÅÇÉÈÊËÍÌÎÏÑÓÒÔÖÕÚÙÛÜÝœŒæÆ', 'aaaaaaceeeeiiiinooooouuuuyyAAAAAACEEEEIIIINOOOOOUUUUYoOaA')),
    '[^a-z0-9]+', ' ', 'g'), '\s+', ' ', 'g'))
$$;

-- recherche contenant une donnée personnelle (téléphone, e-mail) : jamais enregistrée
create or replace function public.search_has_pii(_t text) returns boolean
language sql immutable as $$
  select coalesce(_t, '') ~* '[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}'
      or regexp_replace(coalesce(_t, ''), '[\s.+-]', '', 'g') ~ '\d{8,}'
$$;

-- ---------------------------------------------------------------- Point d'entrée unique (route serveur du site client)
-- _events : [{type:'search', session, qid, q, results, category}, {type:'view', session, product, source},
--            {type:'click', session, qid, pos, product}]
create or replace function public.insights_ingest(_secret text, _events jsonb, _is_bot boolean, _device text, _city text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare st insights_settings; e jsonb; n_s int := 0; n_v int := 0; n_c int := 0; uid uuid := auth.uid(); admin_user boolean;
  norm text; canon text; p products; sess text; bot boolean := coalesce(_is_bot, false); recent int;
begin
  if _secret is null or _secret <> (select value from app_secrets where name = 'link_server') then raise exception 'non autorisé'; end if;
  select * into st from insights_settings where id = 1;
  if not st.collect_enabled or jsonb_typeof(_events) <> 'array' then return jsonb_build_object('ok', true, 'skipped', true); end if;
  admin_user := uid is not null and exists (select 1 from user_roles where user_id = uid and role = 'admin');
  if admin_user then return jsonb_build_object('ok', true, 'skipped', 'admin'); end if;

  for e in select * from jsonb_array_elements(_events) limit 30 loop
    sess := left(coalesce(e->>'session', ''), 64);
    if length(sess) < 8 then continue; end if;
    -- rythme anormal : plus de 120 événements en 10 minutes pour une même session → robot
    if not bot then
      select count(*) into recent from (
        select 1 from search_events where session_id = sess and created_at > now() - interval '10 minutes'
        union all select 1 from product_view_events where session_id = sess and created_at > now() - interval '10 minutes') x;
      if recent > 120 then bot := true; end if;
    end if;

    if e->>'type' = 'search' then
      if length(btrim(coalesce(e->>'q', ''))) < 2 or search_has_pii(e->>'q') then continue; end if;
      norm := left(search_normalize(e->>'q'), 120);
      if length(norm) < 2 then continue; end if;
      -- une même recherche (session + identifiant de recherche) n'est comptée qu'une fois
      if exists (select 1 from search_events where session_id = sess and qid = (e->>'qid')::bigint and term_norm = norm) then continue; end if;
      canon := coalesce((select canonical from search_synonyms where term = norm), norm);
      insert into search_events (session_id, qid, term_raw, term_norm, canonical, results, category, city, device, is_bot)
      values (sess, nullif(e->>'qid', '')::bigint, left(btrim(e->>'q'), 120), norm, canon, greatest(0, coalesce((e->>'results')::int, 0)),
        left(nullif(e->>'category', ''), 80), left(_city, 60), left(_device, 20), bot);
      n_s := n_s + 1;

    elsif e->>'type' = 'view' then
      select * into p from products where id = nullif(e->>'product', '')::uuid;
      if p.id is null then continue; end if;
      -- le vendeur qui regarde ses propres produits n'est pas compté
      if uid is not null and exists (select 1 from sellers s where s.id = p.seller_id and s.owner_id = uid) then continue; end if;
      if exists (select 1 from product_view_events v where v.session_id = sess and v.product_id = p.id
                 and v.created_at > now() - make_interval(mins => st.view_dedup_min)) then continue; end if;
      insert into product_view_events (session_id, product_id, ref_id, category_slug, seller_id, source, city, device, is_bot)
      values (sess, p.id, p.ref_id, p.category_slug, p.seller_id, left(nullif(e->>'source', ''), 40), left(_city, 60), left(_device, 20), bot);
      n_v := n_v + 1;

    elsif e->>'type' = 'click' then
      -- produit ouvert depuis une recherche : relié à cette recherche (premier clic)
      update search_events set clicked_product_id = coalesce(nullif(e->>'product', '')::uuid,
          (select id from products where ref_no = nullif(e->>'ref_no', '')::bigint)),
        clicked_pos = nullif(e->>'pos', '')::int, clicked_at = now()
      where id = (select id from search_events where session_id = sess and qid = nullif(e->>'qid', '')::bigint
                  and clicked_product_id is null order by created_at desc limit 1);
      if found then n_c := n_c + 1; end if;
    end if;
  end loop;
  return jsonb_build_object('ok', true, 'searches', n_s, 'views', n_v, 'clicks', n_c);
end $$;

-- ---------------------------------------------------------------- Résumés quotidiens + conservation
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
    from search_events
    where not is_bot and (created_at at time zone 'Africa/Douala')::date = d
    group by canonical, coalesce(city, '');

    delete from agg_view_daily where day = d;
    insert into agg_view_daily (day, product_id, ref_id, category_slug, seller_id, city, views, sessions, from_search)
    select d, product_id, max(ref_id::text)::uuid, max(category_slug), max(seller_id::text)::uuid, coalesce(city, ''),
      count(*), count(distinct session_id), count(*) filter (where source = 'search')
    from product_view_events
    where not is_bot and (created_at at time zone 'Africa/Douala')::date = d
    group by product_id, coalesce(city, '');
  end loop;
  -- données brutes au-delà de la durée de conservation (les résumés restent)
  delete from search_events where created_at < now() - make_interval(months => st.retention_months);
  get diagnostics ps = row_count;
  delete from product_view_events where created_at < now() - make_interval(months => st.retention_months);
  get diagnostics pv = row_count;
  insert into insights_rollup_log (days, purged_searches, purged_views) values (_days, ps, pv);
  return jsonb_build_object('days', _days, 'purged_searches', ps, 'purged_views', pv);
end $$;

-- ---------------------------------------------------------------- Admin
create or replace function public.admin_insights_collect() returns jsonb
language plpgsql security definer set search_path to 'public' as $$
begin
  perform admin_guard('admin_insights_collect');
  return jsonb_build_object(
    'settings', (select to_jsonb(s) from insights_settings s where id = 1),
    'today', jsonb_build_object(
      'searches', (select count(*) from search_events where not is_bot and created_at > date_trunc('day', now() at time zone 'Africa/Douala') at time zone 'Africa/Douala'),
      'views', (select count(*) from product_view_events where not is_bot and created_at > date_trunc('day', now() at time zone 'Africa/Douala') at time zone 'Africa/Douala'),
      'bots', (select count(*) from search_events where is_bot and created_at > now() - interval '1 day') + (select count(*) from product_view_events where is_bot and created_at > now() - interval '1 day')),
    'totals', jsonb_build_object('searches', (select count(*) from search_events where not is_bot), 'views', (select count(*) from product_view_events where not is_bot),
      'since', least((select min(created_at) from search_events), (select min(created_at) from product_view_events))),
    'top_searches', (select coalesce(jsonb_agg(x), '[]'::jsonb) from (select canonical, sum(searches) n, sum(zero_results) zero from agg_search_daily
        where day > current_date - 30 group by canonical order by sum(searches) desc limit 15) x),
    'unmet', (select coalesce(jsonb_agg(x), '[]'::jsonb) from (select canonical, sum(zero_results) n from agg_search_daily
        where day > current_date - 30 group by canonical having sum(zero_results) > 0 order by sum(zero_results) desc limit 15) x),
    'synonyms', (select coalesce(jsonb_agg(jsonb_build_object('term', term, 'canonical', canonical) order by canonical, term), '[]'::jsonb) from search_synonyms),
    'last_rollup', (select max(ran_at) from insights_rollup_log));
end $$;

create or replace function public.admin_insights_settings(_s jsonb) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
begin
  perform admin_guard('admin_insights_settings');
  update insights_settings set
    collect_enabled = coalesce((_s->>'collect_enabled')::boolean, collect_enabled),
    retention_months = least(60, greatest(1, coalesce((_s->>'retention_months')::int, retention_months))),
    view_dedup_min = least(1440, greatest(1, coalesce((_s->>'view_dedup_min')::int, view_dedup_min))),
    updated_at = now() where id = 1;
  return admin_insights_collect();
end $$;

create or replace function public.admin_save_search_synonym(_term text, _canonical text, _remove boolean default false) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare t text := search_normalize(_term); c text := search_normalize(_canonical);
begin
  perform admin_guard('admin_save_search_synonym');
  if length(t) < 2 then raise exception 'Terme trop court.'; end if;
  if _remove then
    delete from search_synonyms where term = t;
  else
    if length(c) < 2 then raise exception 'Terme de regroupement trop court.'; end if;
    insert into search_synonyms (term, canonical) values (t, c) on conflict (term) do update set canonical = excluded.canonical;
  end if;
  -- les recherches déjà enregistrées suivent le nouveau regroupement
  update search_events set canonical = coalesce((select canonical from search_synonyms where term = term_norm), term_norm) where term_norm = t;
  perform insights_rollup(400);
  return admin_insights_collect();
end $$;

insert into public.admin_fn_sections (fn, sections) values
  ('admin_insights_collect', array['analytics', 'marketing']), ('admin_insights_settings', array['analytics', 'marketing']),
  ('admin_save_search_synonym', array['analytics', 'marketing'])
on conflict (fn) do update set sections = excluded.sections;

-- ---------------------------------------------------------------- Droits + tâches planifiées
do $$
declare f text;
begin
  foreach f in array array['insights_ingest(text,jsonb,boolean,text,text)'] loop
    execute format('revoke all on function public.%s from public', f);
    execute format('grant execute on function public.%s to anon, authenticated', f);  -- protégé par le secret serveur
  end loop;
  execute 'revoke all on function public.insights_rollup(integer) from public, anon, authenticated';
  foreach f in array array['admin_insights_collect()','admin_insights_settings(jsonb)','admin_save_search_synonym(text,text,boolean)'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

do $$ begin
  perform cron.unschedule('insights-rollup-hourly') where exists (select 1 from cron.job where jobname = 'insights-rollup-hourly');
  perform cron.unschedule('insights-rollup-nightly') where exists (select 1 from cron.job where jobname = 'insights-rollup-nightly');
  -- jour en cours + veille toutes les heures ; consolidation des 7 derniers jours chaque nuit (3 h 10, heure du Cameroun)
  perform cron.schedule('insights-rollup-hourly', '5 * * * *', 'select public.insights_rollup(2)');
  perform cron.schedule('insights-rollup-nightly', '10 2 * * *', 'select public.insights_rollup(7)');
end $$;
