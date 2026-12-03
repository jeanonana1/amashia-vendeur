-- =====================================================================================
-- Reconnaissance d'image (Google Gemini Embedding 2) : empreintes des photos produits.
--   * pgvector, empreintes 768 dimensions normalisées, distance cosinus, index HNSW ;
--   * le modèle utilisé est enregistré avec chaque empreinte (si le modèle change : recalcul) ;
--   * calcul asynchrone par la fonction serveur « image-embed » (seule à lire GEMINI_API_KEY),
--     file de tâches avec nouvelles tentatives espacées (palier gratuit : erreurs 429) ;
--   * l'image sert uniquement à TROUVER des candidats ; l'identité reste confirmée par le vendeur / l'admin.
-- Ajouts uniquement : aucune donnée supprimée.
-- =====================================================================================

create extension if not exists vector with schema extensions;

create table if not exists public.image_ai_state (
  id integer primary key default 1 check (id = 1),
  enabled boolean not null default false,          -- faux tant que la clé est absente ou invalide
  key_present boolean not null default false,
  model text not null default 'gemini-embedding-2',
  dims integer not null default 768,
  last_error text,
  last_run_at timestamptz,
  updated_at timestamptz not null default now()
);
insert into public.image_ai_state (id) values (1) on conflict do nothing;

create table if not exists public.product_image_embeddings (
  id uuid primary key default gen_random_uuid(),
  product_id uuid not null references public.products(id),
  image_url text not null,
  model text not null,
  dims integer not null,
  embedding extensions.vector(768) not null,
  created_at timestamptz not null default now(),
  unique (product_id, image_url, model)
);
create index if not exists product_image_embeddings_hnsw on public.product_image_embeddings
  using hnsw (embedding extensions.vector_cosine_ops);
create index if not exists product_image_embeddings_product on public.product_image_embeddings(product_id, model);

create table if not exists public.image_embed_jobs (
  id uuid primary key default gen_random_uuid(),
  product_id uuid not null references public.products(id),
  image_url text not null,
  status text not null default 'pending',          -- pending | processing | done | failed | skipped
  attempts integer not null default 0,
  next_at timestamptz not null default now(),
  last_error text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (product_id, image_url)
);
create index if not exists image_embed_jobs_due on public.image_embed_jobs(status, next_at);

-- journal des appels (suivi du coût)
create table if not exists public.ai_usage_log (
  day date not null default (now() at time zone 'Africa/Douala')::date,
  provider text not null,
  model text not null,
  calls integer not null default 0,
  ok integer not null default 0,
  errors integer not null default 0,
  rate_limited integer not null default 0,
  primary key (day, provider, model)
);

do $$
declare t text;
begin
  foreach t in array array['image_ai_state','product_image_embeddings','image_embed_jobs','ai_usage_log'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists "admin lecture" on public.%I', t);
    execute format('create policy "admin lecture" on public.%I for select using (public.is_admin())', t);
    execute format('revoke insert, update, delete on public.%I from anon, authenticated', t);
  end loop;
end $$;

-- ---------------------------------------------------------------- File : nouvelles photos
create or replace function public.image_embed_enqueue(_product uuid) returns integer
language plpgsql security definer set search_path to 'public' as $$
declare p products; n int := 0; u text; m text;
begin
  select * into p from products where id = _product;
  if p.id is null then return 0; end if;
  select model into m from image_ai_state where id = 1;
  for u in select v from jsonb_array_elements_text(coalesce(p.images, '[]'::jsonb)) with ordinality x(v, i)
           where v ~ '^https?://' order by i limit 3 loop
    if exists (select 1 from product_image_embeddings e where e.product_id = p.id and e.image_url = u and e.model = m) then continue; end if;
    insert into image_embed_jobs (product_id, image_url) values (p.id, u)
    on conflict (product_id, image_url) do update set status = 'pending', attempts = 0, next_at = now(), last_error = null, updated_at = now()
      where image_embed_jobs.status in ('done', 'failed', 'skipped');
    n := n + 1;
  end loop;
  return n;
end $$;

create or replace function public.trg_product_images_embed() returns trigger
language plpgsql security definer set search_path to 'public' as $$
begin
  -- ne bloque jamais la publication : simple mise en file
  begin
    if tg_op = 'INSERT' or new.images is distinct from old.images then perform image_embed_enqueue(new.id); end if;
  exception when others then null;
  end;
  return new;
end $$;
drop trigger if exists product_images_embed on public.products;
create trigger product_images_embed after insert or update of images on public.products
  for each row execute function public.trg_product_images_embed();

-- ---------------------------------------------------------------- Pour la fonction serveur (rôle service uniquement)
create or replace function public.image_embed_claim(_n integer default 5) returns setof public.image_embed_jobs
language sql security definer set search_path to 'public' as $$
  update image_embed_jobs j set status = 'processing', attempts = attempts + 1, updated_at = now()
  where j.id in (select id from image_embed_jobs where status in ('pending', 'failed') and next_at <= now() and attempts < 8
                 order by next_at limit greatest(1, least(_n, 20)) for update skip locked)
  returning j.*;
$$;

create or replace function public.image_embed_save(_job uuid, _vec text, _model text, _dims integer) returns void
language plpgsql security definer set search_path to 'public' as $$
declare j image_embed_jobs;
begin
  select * into j from image_embed_jobs where id = _job;
  insert into product_image_embeddings (product_id, image_url, model, dims, embedding)
  values (j.product_id, j.image_url, _model, _dims, _vec::extensions.vector)
  on conflict (product_id, image_url, model) do update set embedding = excluded.embedding, dims = excluded.dims, created_at = now();
  update image_embed_jobs set status = 'done', last_error = null, updated_at = now() where id = _job;
end $$;

-- erreur : nouvelle tentative espacée (backoff exponentiel : 2, 4, 8… min, plafonné à 6 h)
create or replace function public.image_embed_fail(_job uuid, _error text, _rate_limited boolean, _permanent boolean default false) returns void
language sql security definer set search_path to 'public' as $$
  update image_embed_jobs set
    status = case when _permanent then 'skipped' else 'failed' end,
    attempts = case when _rate_limited then greatest(attempts - 1, 0) else attempts end,  -- un 429 ne consomme pas d'essai
    next_at = now() + least(interval '6 hours', make_interval(mins => power(2, greatest(attempts, 1))::int)),
    last_error = left(_error, 500), updated_at = now()
  where id = _job;
$$;

create or replace function public.image_ai_log(_model text, _ok integer, _errors integer, _rate_limited integer) returns void
language sql security definer set search_path to 'public' as $$
  insert into ai_usage_log (provider, model, calls, ok, errors, rate_limited)
  values ('gemini', _model, _ok + _errors + _rate_limited, _ok, _errors, _rate_limited)
  on conflict (day, provider, model) do update set calls = ai_usage_log.calls + excluded.calls, ok = ai_usage_log.ok + excluded.ok,
    errors = ai_usage_log.errors + excluded.errors, rate_limited = ai_usage_log.rate_limited + excluded.rate_limited;
$$;

create or replace function public.image_ai_set_state(_enabled boolean, _key_present boolean, _model text, _error text) returns void
language sql security definer set search_path to 'public' as $$
  update image_ai_state set enabled = _enabled, key_present = _key_present, model = coalesce(nullif(_model, ''), model),
    last_error = _error, last_run_at = now(), updated_at = now() where id = 1;
$$;

-- références les plus proches d'une empreinte (photo d'un vendeur en cours de création de fiche)
create or replace function public.match_refs_by_vector(_vec text, _threshold numeric, _exclude_seller uuid default null) returns jsonb
language sql stable security definer set search_path to 'public', 'extensions' as $$
  select coalesce(jsonb_agg(x order by (x->>'score')::numeric desc), '[]'::jsonb) from (
    select jsonb_build_object('ref_id', c.id, 'title', c.title, 'brand', c.brand, 'score', round(max(1 - (e.embedding <=> _vec::extensions.vector))::numeric, 3),
      'image', (select v from products p2, jsonb_array_elements_text(coalesce(p2.images, '[]'::jsonb)) v where p2.ref_id = c.id and v ~ '^https?://' limit 1),
      'variants', (select coalesce(jsonb_agg(distinct col), '[]'::jsonb) from products p3, jsonb_array_elements_text(coalesce(p3.colors, '[]'::jsonb)) col where p3.ref_id = c.id)) x
    from product_image_embeddings e join products p on p.id = e.product_id join catalog_refs c on c.id = p.ref_id, image_ai_state st
    where st.id = 1 and e.model = st.model and p.is_published and (_exclude_seller is null or p.seller_id <> _exclude_seller)
    group by c.id, c.title, c.brand
    having max(1 - (e.embedding <=> _vec::extensions.vector)) >= _threshold
    order by max(1 - (e.embedding <=> _vec::extensions.vector)) desc
    limit 3) q;
$$;

-- similarité d'image entre deux produits (même modèle d'empreinte), null si inconnue
create or replace function public.product_image_similarity(_a uuid, _b uuid) returns numeric
language sql stable security definer set search_path to 'public', 'extensions' as $$
  select max(1 - (ea.embedding <=> eb.embedding))::numeric
  from product_image_embeddings ea join product_image_embeddings eb on eb.product_id = _b and eb.model = ea.model, image_ai_state st
  where ea.product_id = _a and st.id = 1 and ea.model = st.model;
$$;

-- ---------------------------------------------------------------- Admin : état, coût, rattrapage
create or replace function public.admin_image_ai_status() returns jsonb
language plpgsql security definer set search_path to 'public' as $$
begin
  perform admin_guard('admin_image_ai_status');
  return (select jsonb_build_object(
    'state', to_jsonb(s),
    'threshold', (select image_similarity from reassign_settings where id = 1),
    'embeddings', (select count(*) from product_image_embeddings e where e.model = s.model),
    'products_with', (select count(distinct product_id) from product_image_embeddings e where e.model = s.model),
    'products_total', (select count(*) from products where is_published and exists (select 1 from jsonb_array_elements_text(coalesce(images, '[]'::jsonb)) v where v ~ '^https?://')),
    'queue', (select jsonb_object_agg(status, n) from (select status, count(*) n from image_embed_jobs group by status) q),
    'last_errors', (select coalesce(jsonb_agg(distinct last_error), '[]'::jsonb) from (select last_error from image_embed_jobs where last_error is not null order by updated_at desc limit 5) q),
    'usage', (select coalesce(jsonb_agg(to_jsonb(u) order by u.day desc), '[]'::jsonb) from ai_usage_log u where u.day > (now() at time zone 'Africa/Douala')::date - 14))
  from image_ai_state s where s.id = 1);
end $$;

create or replace function public.admin_image_ai_backfill() returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare n int := 0; p record;
begin
  perform admin_guard('admin_image_ai_backfill');
  for p in select id from products where is_published loop n := n + image_embed_enqueue(p.id); end loop;
  update image_embed_jobs set status = 'pending', next_at = now(), attempts = 0 where status = 'failed';
  return jsonb_build_object('queued', n);
end $$;

insert into public.admin_fn_sections (fn, sections) values
  ('admin_image_ai_status', array['commandes', 'produits']), ('admin_image_ai_backfill', array['commandes', 'produits'])
on conflict (fn) do update set sections = excluded.sections;

-- ---------------------------------------------------------------- Branchement : réattribution et produits à vérifier
-- priorité 3 (« produits similaires ») : nom proche OU photo proche (au-dessus du seuil réglé dans l'admin)
create or replace function public.reassign_search(_r uuid) returns integer
language plpgsql security definer set search_path to 'public' as $$
declare r order_item_reassignments; it order_items; op products; st reassign_settings; c couriers; n int; plat float8; plng float8;
begin
  select * into r from order_item_reassignments where id = _r;
  select * into it from order_items where id = r.order_item_id;
  select * into op from products where id = r.origin_product_id;
  select * into st from reassign_settings where id = 1;
  select * into c from couriers where id = r.courier_id;
  plat := c.last_lat; plng := c.last_lng;
  if plat is null then select s.pickup_lat, s.pickup_lng into plat, plng from sellers s where s.id = r.origin_seller_id; end if;

  insert into reassignment_candidates (reassignment_id, product_id, seller_id, rank, match_level, price, distance_km)
  select _r, x.id, x.seller_id, 0, x.lvl, x.price, x.km
  from (
    select p.id, p.seller_id, public.product_variant_price(p.id, it.color, it.size) price,
      public.km_between(plat, plng, s.pickup_lat, s.pickup_lng) km,
      case when p.ref_id = op.ref_id and p.condition = op.condition and public.product_has_variant(p.id, it.color, it.size) then 1
           when p.ref_id = op.ref_id then 2
           else 3 end lvl,
      s.rating
    from products p join sellers s on s.id = p.seller_id
    where p.is_published and p.stock >= it.quantity and s.is_active
      and p.seller_id <> r.origin_seller_id
      and p.warranty_months >= op.warranty_months
      and not exists (select 1 from reassignment_candidates rc where rc.reassignment_id = _r and rc.seller_id = p.seller_id)
      and (p.ref_id = op.ref_id
           or (p.subcategory_slug = op.subcategory_slug and p.condition = op.condition
               and abs(p.price_fcfa - op.price_fcfa) <= op.price_fcfa * st.similar_price_pct / 100.0
               and (similarity(lower(p.title), lower(op.title)) > 0.35
                    or coalesce(public.product_image_similarity(op.id, p.id), 0) >= st.image_similarity)))
  ) x
  order by x.lvl, x.km nulls last, abs(x.price - r.client_unit_price), x.rating desc nulls last
  limit greatest(st.max_candidates, 1)
  on conflict do nothing;

  update reassignment_candidates rc set rank = q.rk
  from (select rc2.id, row_number() over (order by rc2.match_level, rc2.distance_km nulls last, abs(rc2.price - r.client_unit_price), s.rating desc nulls last) rk
        from reassignment_candidates rc2 join sellers s on s.id = rc2.seller_id where rc2.reassignment_id = _r) q
  where rc.id = q.id;
  get diagnostics n = row_count;
  perform reassign_log(_r, 'search', jsonb_build_object('candidates', n));
  return n;
end $$;

-- produits à vérifier : nom proche OU photo proche, chez deux vendeurs différents
create or replace function public.admin_catalog_review() returns jsonb
language plpgsql security definer set search_path to 'public', 'extensions' as $$
declare th numeric;
begin
  perform admin_guard('admin_catalog_review');
  select image_similarity into th from reassign_settings where id = 1;
  return (select coalesce(jsonb_agg(x order by greatest((x->>'score')::numeric, coalesce((x->>'image_score')::numeric, 0)) desc), '[]'::jsonb) from (
    select jsonb_build_object('a_id', a.id, 'a_title', a.title, 'a_seller', sa.name, 'a_price', a.price_fcfa, 'a_ref', a.ref_id,
      'b_id', b.id, 'b_title', b.title, 'b_seller', sb.name, 'b_price', b.price_fcfa, 'b_ref', b.ref_id,
      'score', round(similarity(lower(a.title), lower(b.title))::numeric, 2),
      'image_score', round(public.product_image_similarity(a.id, b.id), 2)) x
    from products a join products b on a.id < b.id and a.seller_id <> b.seller_id and a.ref_id is distinct from b.ref_id
    join sellers sa on sa.id = a.seller_id join sellers sb on sb.id = b.seller_id
    where (a.subcategory_slug = b.subcategory_slug and similarity(lower(a.title), lower(b.title)) > 0.45)
       or coalesce(public.product_image_similarity(a.id, b.id), 0) >= th
    limit 100) q);
end $$;

-- ---------------------------------------------------------------- Tâche planifiée : la file est traitée chaque minute
do $$ begin
  perform cron.unschedule('image-embed') where exists (select 1 from cron.job where jobname = 'image-embed');
  perform cron.schedule('image-embed', '* * * * *', $cron$
    select net.http_post(url := 'https://oawobzuyjkcnmaorqfmh.supabase.co/functions/v1/image-embed',
      body := '{"mode": "sweep"}'::jsonb, headers := '{"Content-Type": "application/json"}'::jsonb, timeout_milliseconds := 55000)
    where exists (select 1 from public.image_embed_jobs where status in ('pending', 'failed') and next_at <= now() and attempts < 8);
  $cron$);
end $$;

-- ---------------------------------------------------------------- Droits
do $$
declare f text;
begin
  foreach f in array array['image_embed_enqueue(uuid)','image_embed_claim(integer)','image_embed_save(uuid,text,text,integer)',
    'image_embed_fail(uuid,text,boolean,boolean)','image_ai_log(text,integer,integer,integer)','image_ai_set_state(boolean,boolean,text,text)',
    'match_refs_by_vector(text,numeric,uuid)','product_image_similarity(uuid,uuid)'] loop
    execute format('revoke all on function public.%s from public, anon, authenticated', f);
    execute format('grant execute on function public.%s to service_role', f);
  end loop;
  foreach f in array array['admin_image_ai_status()','admin_image_ai_backfill()'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

-- rattrapage : toutes les photos des produits existants sont mises en file (traitées par petits lots)
do $$ declare p record; begin
  for p in select id from public.products where is_published loop perform public.image_embed_enqueue(p.id); end loop;
end $$;
