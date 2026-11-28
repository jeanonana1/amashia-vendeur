-- =====================================================================================
-- Système de liens d'Amachia : adresses officielles, liens courts de partage, suivi de navigation,
-- et socle pour l'affiliation à venir. Migration ADDITIVE : rien n'est supprimé.
-- =====================================================================================

-- ---------- 1. Numéro court et stable de chaque produit (adresse /{slug}/p/{ref_no}) ----------
create sequence if not exists public.products_ref_no_seq start 10001;
alter table public.products add column if not exists ref_no bigint;
update public.products set ref_no = nextval('public.products_ref_no_seq') where ref_no is null;
alter table public.products alter column ref_no set default nextval('public.products_ref_no_seq');
alter table public.products alter column ref_no set not null;
create unique index if not exists products_ref_no_key on public.products(ref_no);

-- le numéro ne change jamais (sinon les liens casseraient)
create or replace function public.products_ref_no_lock() returns trigger language plpgsql as $$
begin
  if new.ref_no is distinct from old.ref_no then new.ref_no := old.ref_no; end if;
  return new;
end $$;
drop trigger if exists products_ref_no_lock on public.products;
create trigger products_ref_no_lock before update on public.products for each row execute function public.products_ref_no_lock();

-- ---------- 2. Historique des anciens slugs (boutiques, catégories, rayons) → redirection 301 ----------
create table if not exists public.slug_history (
  entity_type text not null check (entity_type in ('shop', 'category', 'rayon')),
  old_slug text not null,
  entity_id uuid not null,
  changed_at timestamptz not null default now(),
  primary key (entity_type, old_slug)
);
alter table public.slug_history enable row level security;
drop policy if exists "slug_history lecture" on public.slug_history;
create policy "slug_history lecture" on public.slug_history for select using (true);

create or replace function public.slug_history_track() returns trigger language plpgsql security definer set search_path to 'public' as $$
declare kind text := tg_argv[0];
begin
  if new.slug is distinct from old.slug and coalesce(old.slug, '') <> '' then
    insert into slug_history (entity_type, old_slug, entity_id) values (kind, old.slug, old.id)
    on conflict (entity_type, old_slug) do update set entity_id = excluded.entity_id, changed_at = now();
  end if;
  return new;
end $$;
drop trigger if exists sellers_slug_history on public.sellers;
create trigger sellers_slug_history after update of slug on public.sellers for each row execute function public.slug_history_track('shop');
drop trigger if exists categories_slug_history on public.categories;
create trigger categories_slug_history after update of slug on public.categories for each row execute function public.slug_history_track('category');
drop trigger if exists subcategories_slug_history on public.subcategories;
create trigger subcategories_slug_history after update of slug on public.subcategories for each row execute function public.slug_history_track('rayon');

-- slug actuel à partir d'un ancien slug (null si inconnu)
create or replace function public.slug_current(_type text, _slug text) returns text
language sql stable security definer set search_path to 'public' as $$
  select case h.entity_type
    when 'shop' then (select s.slug from sellers s where s.id = h.entity_id)
    when 'category' then (select c.slug from categories c where c.id = h.entity_id)
    when 'rayon' then (select x.slug from subcategories x where x.id = h.entity_id) end
  from slug_history h where h.entity_type = _type and h.old_slug = _slug
$$;
grant execute on function public.slug_current(text, text) to anon, authenticated;

-- ---------- 3. Affiliation (socle, programme pas encore ouvert) ----------
create table if not exists public.affiliates (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null unique references auth.users(id) on delete cascade,
  code text not null unique check (code ~ '^[2-9A-HJ-NP-Za-kmnp-z]{6,10}$'),
  status text not null default 'pending' check (status in ('pending', 'active', 'suspended')),
  commission_pct numeric(5,2) check (commission_pct is null or (commission_pct >= 0 and commission_pct <= 50)),
  payout_method text,
  created_at timestamptz not null default now(),
  approved_at timestamptz
);
alter table public.affiliates enable row level security;
drop policy if exists "affiliates soi-meme" on public.affiliates;
create policy "affiliates soi-meme" on public.affiliates for select using (user_id = auth.uid() or public.is_admin());

-- commandes attribuées à un affilié (le calcul des commissions viendra avec le lancement du programme)
create table if not exists public.affiliate_conversions (
  id uuid primary key default gen_random_uuid(),
  affiliate_id uuid not null references public.affiliates(id) on delete cascade,
  order_id uuid not null unique references public.orders(id) on delete cascade,
  short_link_id uuid,
  order_total_fcfa integer,
  commission_fcfa integer,
  status text not null default 'pending' check (status in ('pending', 'approved', 'rejected', 'paid')),
  created_at timestamptz not null default now()
);
alter table public.affiliate_conversions enable row level security;
drop policy if exists "conversions affilie" on public.affiliate_conversions;
create policy "conversions affilie" on public.affiliate_conversions for select
  using (public.is_admin() or exists (select 1 from affiliates a where a.id = affiliate_id and a.user_id = auth.uid()));

-- ---------- 4. Liens courts ----------
create table if not exists public.short_links (
  id uuid primary key default gen_random_uuid(),
  code text not null unique check (code ~ '^[2-9A-HJ-NP-Za-kmnp-z]{6}$'),
  target_type text not null check (target_type in ('product', 'shop', 'category', 'rayon', 'promo', 'referral')),
  target_id text not null,              -- produit / boutique / catégorie / rayon : identifiant (uuid) ; promo : nom de page ; parrainage : affilié
  source text not null default 'copy' check (source ~ '^[a-z0-9_:-]{1,60}$'),
  label text,                           -- nom lisible d'une campagne
  created_by uuid references auth.users(id) on delete set null,
  seller_id uuid references public.sellers(id) on delete cascade,   -- boutique concernée (pour les statistiques du vendeur)
  affiliate_id uuid references public.affiliates(id) on delete set null,
  created_at timestamptz not null default now(),
  click_count integer not null default 0,
  last_clicked_at timestamptz,
  is_active boolean not null default true
);
create unique index if not exists short_links_reuse on public.short_links
  (target_type, target_id, source, coalesce(created_by, '00000000-0000-0000-0000-000000000000'::uuid), coalesce(affiliate_id, '00000000-0000-0000-0000-000000000000'::uuid));
create index if not exists short_links_seller on public.short_links(seller_id);
alter table public.short_links enable row level security;
drop policy if exists "short_links vendeur" on public.short_links;
create policy "short_links vendeur" on public.short_links for select using (
  public.is_admin()
  or created_by = auth.uid()
  or exists (select 1 from sellers s where s.id = seller_id and s.owner_id = auth.uid()));

create table if not exists public.short_link_clicks (
  id bigserial primary key,
  link_id uuid not null references public.short_links(id) on delete cascade,
  clicked_at timestamptz not null default now(),
  country text, city text, device text, referrer_host text,
  is_bot boolean not null default false,
  ip_hash text                           -- empreinte salée et tronquée, jamais l'adresse IP
);
create index if not exists short_link_clicks_link on public.short_link_clicks(link_id, clicked_at desc);
alter table public.short_link_clicks enable row level security;
drop policy if exists "clicks vendeur" on public.short_link_clicks;
create policy "clicks vendeur" on public.short_link_clicks for select using (exists (
  select 1 from short_links l left join sellers s on s.id = l.seller_id
  where l.id = link_id and (public.is_admin() or l.created_by = auth.uid() or s.owner_id = auth.uid())));

-- secret partagé uniquement avec le serveur du site (enregistrement des clics) ; aucune lecture publique
create table if not exists public.app_secrets (name text primary key, value text not null, created_at timestamptz not null default now());
alter table public.app_secrets enable row level security;
-- valeurs aléatoires générées dans la base (jamais écrites dans le code)
insert into public.app_secrets (name, value) values ('link_salt', encode(extensions.gen_random_bytes(24), 'hex')) on conflict (name) do nothing;
insert into public.app_secrets (name, value) values ('link_server', encode(extensions.gen_random_bytes(32), 'hex')) on conflict (name) do nothing;

-- limitation des abus (création de liens, événements de navigation)
create table if not exists public.link_rate_limits (ip_hash text not null, bucket text not null, window_start timestamptz not null, n integer not null default 0, primary key (ip_hash, bucket, window_start));
alter table public.link_rate_limits enable row level security;

-- empreinte de l'appelant (adresse transmise par l'hébergeur), salée et tronquée
create or replace function public.link_caller_hash() returns text language plpgsql stable security definer set search_path to 'public', 'extensions' as $$
declare h json; ip text; salt text;
begin
  begin h := current_setting('request.headers', true)::json; exception when others then h := null; end;
  ip := coalesce(h->>'cf-connecting-ip', split_part(coalesce(h->>'x-forwarded-for', ''), ',', 1), 'inconnu');
  select value into salt from app_secrets where name = 'link_salt';
  return left(encode(extensions.digest(coalesce(salt, '') || btrim(ip), 'sha256'), 'hex'), 16);
end $$;

create or replace function public.link_rate_ok(_bucket text, _max integer, _minutes integer) returns boolean
language plpgsql security definer set search_path to 'public' as $$
declare k text := public.link_caller_hash(); w timestamptz := date_trunc('minute', now()) - make_interval(mins => (extract(minute from now())::int % _minutes)); c integer;
begin
  insert into link_rate_limits (ip_hash, bucket, window_start, n) values (k, _bucket, w, 1)
  on conflict (ip_hash, bucket, window_start) do update set n = link_rate_limits.n + 1 returning n into c;
  delete from link_rate_limits where window_start < now() - interval '1 day' and random() < 0.02;
  return c <= _max;
end $$;

-- code de 6 caractères aléatoires (générateur cryptographique), sans 0 O o 1 l I
create or replace function public.short_link_new_code() returns text language plpgsql volatile set search_path to 'public', 'extensions' as $$
declare alphabet constant text := '23456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnpqrstuvwxyz'; -- 56 caractères
  b bytea; i int; v int; c text;
begin
  loop
    c := '';
    while length(c) < 6 loop
      b := extensions.gen_random_bytes(16);
      for i in 0..15 loop
        v := get_byte(b, i);
        if v < 224 and length(c) < 6 then c := c || substr(alphabet, (v % 56) + 1, 1); end if;  -- 224 = 4 × 56 : pas de biais
      end loop;
    end loop;
    exit when not exists (select 1 from short_links s where s.code = c);  -- unicité vérifiée, nouveau tirage sinon
  end loop;
  return c;
end $$;

-- cible → boutique concernée (pour les statistiques vendeur), et vérification que la cible existe
create or replace function public.short_link_target_seller(_type text, _id text) returns uuid
language plpgsql stable security definer set search_path to 'public' as $$
declare sid uuid;
begin
  if _type = 'product' then
    select p.seller_id into sid from products p where p.id::text = _id;
    if not found then raise exception 'Produit introuvable'; end if;
  elsif _type = 'shop' then
    select s.id into sid from sellers s where s.id::text = _id;
    if not found then raise exception 'Boutique introuvable'; end if;
  elsif _type = 'category' then
    if not exists (select 1 from categories c where c.id::text = _id) then raise exception 'Catégorie introuvable'; end if;
  elsif _type = 'rayon' then
    if not exists (select 1 from subcategories x where x.id::text = _id) then raise exception 'Rayon introuvable'; end if;
  elsif _type = 'promo' then
    if _id not in ('ventes-flash', 'promotions', 'prime', 'accueil') then raise exception 'Page inconnue'; end if;
  elsif _type = 'referral' then
    if not exists (select 1 from affiliates a where a.id::text = _id) then raise exception 'Affilié introuvable'; end if;
  else raise exception 'Type de lien inconnu';
  end if;
  return sid;
end $$;

-- création (ou réutilisation) d'un lien court — utilisable par tous, limité par appareil
create or replace function public.short_link_get(_target_type text, _target_id text, _source text default 'copy', _label text default null, _affiliate_code text default null)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare uid uuid := auth.uid(); src text := lower(btrim(coalesce(_source, 'copy'))); sid uuid; aff uuid; l short_links;
begin
  if src !~ '^[a-z0-9_:-]{1,60}$' then raise exception 'Source invalide'; end if;
  -- les campagnes nommées sont réservées aux comptes connectés
  if src like 'campaign:%' and uid is null then raise exception 'Connectez-vous pour créer un lien de campagne.'; end if;
  sid := public.short_link_target_seller(_target_type, _target_id);
  if _affiliate_code is not null then
    select a.id into aff from affiliates a where a.code = _affiliate_code and a.status = 'active';
  end if;
  select * into l from short_links s
   where s.target_type = _target_type and s.target_id = _target_id and s.source = src
     and coalesce(s.created_by, '00000000-0000-0000-0000-000000000000'::uuid) = coalesce(uid, '00000000-0000-0000-0000-000000000000'::uuid)
     and coalesce(s.affiliate_id, '00000000-0000-0000-0000-000000000000'::uuid) = coalesce(aff, '00000000-0000-0000-0000-000000000000'::uuid);
  if l.id is not null then
    if not l.is_active then update short_links set is_active = true where id = l.id; end if;
    return jsonb_build_object('code', l.code, 'reused', true);
  end if;
  -- limite anti-abus, sauf pour un vendeur qui crée les liens de ses propres produits / de sa boutique
  if not (uid is not null and sid is not null and exists (select 1 from sellers s2 where s2.id = sid and s2.owner_id = uid))
     and not public.link_rate_ok('create', 40, 10) then raise exception 'Trop de liens créés : réessayez dans quelques minutes.'; end if;
  insert into short_links (code, target_type, target_id, source, label, created_by, seller_id, affiliate_id)
  values (public.short_link_new_code(), _target_type, _target_id, src, nullif(left(btrim(coalesce(_label, '')), 80), ''), uid, sid, aff)
  returning * into l;
  return jsonb_build_object('code', l.code, 'reused', false);
end $$;
grant execute on function public.short_link_get(text, text, text, text, text) to anon, authenticated;

-- ouverture d'un lien court (appelée par le serveur du site, avec le secret) : cible à jour + clic enregistré
create or replace function public.short_link_open(_secret text, _code text, _is_bot boolean, _device text, _referrer text, _country text, _city text, _ip_hash text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare l short_links; out jsonb; p record; s record; c record; x record;
begin
  if _secret is null or _secret <> (select value from app_secrets where name = 'link_server') then raise exception 'non autorisé'; end if;
  select * into l from short_links where code = _code;
  if l.id is null or not l.is_active then return jsonb_build_object('kind', 'home'); end if;
  insert into short_link_clicks (link_id, is_bot, device, referrer_host, country, city, ip_hash)
  values (l.id, coalesce(_is_bot, false), left(_device, 20), left(_referrer, 120), left(_country, 4), left(_city, 60), left(_ip_hash, 16));
  if not coalesce(_is_bot, false) then update short_links set click_count = click_count + 1, last_clicked_at = now() where id = l.id; end if;

  if l.target_type = 'product' then
    select pr.ref_no, pr.title, pr.is_published, pr.category_slug, se.slug as shop_slug, se.is_active as shop_active
      into p from products pr left join sellers se on se.id = pr.seller_id where pr.id::text = l.target_id;
    out := jsonb_build_object('kind', 'product', 'ref_no', p.ref_no, 'title', p.title, 'published', coalesce(p.is_published, false),
      'shop_slug', case when p.shop_active then p.shop_slug end, 'category_slug', p.category_slug);
  elsif l.target_type = 'shop' then
    select slug, is_active into s from sellers where id::text = l.target_id;
    out := case when s.slug is not null and s.is_active then jsonb_build_object('kind', 'shop', 'slug', s.slug) else jsonb_build_object('kind', 'home') end;
  elsif l.target_type = 'category' then
    select slug into c from categories where id::text = l.target_id;
    out := case when c.slug is not null then jsonb_build_object('kind', 'category', 'slug', c.slug) else jsonb_build_object('kind', 'home') end;
  elsif l.target_type = 'rayon' then
    select x2.slug, ca.slug as cat_slug into x from subcategories x2 left join categories ca on ca.id = x2.category_id where x2.id::text = l.target_id;
    out := case when x.slug is not null then jsonb_build_object('kind', 'rayon', 'slug', x.slug, 'category_slug', x.cat_slug) else jsonb_build_object('kind', 'home') end;
  elsif l.target_type = 'promo' then
    out := jsonb_build_object('kind', 'page', 'page', l.target_id);
  else
    out := jsonb_build_object('kind', 'home');
  end if;
  return out || jsonb_build_object('source', l.source,
    'aff', (select a.code from affiliates a where a.id = coalesce(l.affiliate_id, case when l.target_type = 'referral' then l.target_id::uuid end) and a.status = 'active'));
end $$;
grant execute on function public.short_link_open(text, text, boolean, text, text, text, text, text) to anon, authenticated;

-- ---------- 5. Suivi de navigation (d'où vient le clic vers un produit) ----------
create table if not exists public.navigation_events (
  id bigserial primary key,
  created_at timestamptz not null default now(),
  product_id uuid references public.products(id) on delete set null,
  path text,
  ref text, source text, page integer, pos integer,
  q text, qid bigint,
  variant text,
  session_id text                        -- identifiant aléatoire de visite, sans donnée personnelle
);
create index if not exists navigation_events_product on public.navigation_events(product_id, created_at desc);
create index if not exists navigation_events_source on public.navigation_events(source, created_at desc);
alter table public.navigation_events enable row level security;
drop policy if exists "navigation admin" on public.navigation_events;
create policy "navigation admin" on public.navigation_events for select using (public.is_admin());

create or replace function public.track_navigation(_ref text, _q text, _qid bigint, _pos integer, _product_ref bigint, _path text, _variant text, _session text)
returns void language plpgsql security definer set search_path to 'public' as $$
declare r text := lower(left(btrim(coalesce(_ref, '')), 60)); src text; pg integer; pid uuid;
begin
  if r !~ '^[a-z0-9_:-]+$' then return; end if;
  if not public.link_rate_ok('nav', 120, 1) then return; end if;
  src := split_part(r, '_', 1);
  if src = 'share' then src := 'share_' || split_part(r, '_', 2); end if;
  pg := nullif(regexp_replace(split_part(r, '_', 2), '\D', '', 'g'), '')::integer;
  if _product_ref is not null then select id into pid from products where ref_no = _product_ref; end if;
  insert into navigation_events (product_id, path, ref, source, page, pos, q, qid, variant, session_id)
  values (pid, left(_path, 200), r, left(src, 40), pg, case when _pos between 0 and 10000 then _pos end,
          nullif(left(btrim(coalesce(_q, '')), 100), ''), _qid, nullif(left(btrim(coalesce(_variant, '')), 60), ''), left(_session, 40));
end $$;
grant execute on function public.track_navigation(text, text, bigint, integer, bigint, text, text, text) to anon, authenticated;

-- ---------- 6. Affiliation : rattacher une commande au lien affilié du visiteur ----------
create or replace function public.affiliate_attach_order(_order uuid, _code text) returns void
language plpgsql security definer set search_path to 'public' as $$
declare a affiliates; o orders;
begin
  select * into a from affiliates where code = _code and status = 'active';
  if a.id is null then return; end if;
  select * into o from orders where id = _order and created_at > now() - interval '2 hours';
  if o.id is null or o.user_id is distinct from auth.uid() or a.user_id = o.user_id then return; end if;   -- seulement sa propre commande récente, jamais soi-même
  insert into affiliate_conversions (affiliate_id, order_id, order_total_fcfa) values (a.id, o.id, o.total_fcfa) on conflict (order_id) do nothing;
end $$;
grant execute on function public.affiliate_attach_order(uuid, text) to authenticated;

-- ---------- 7. Statistiques ----------
-- vendeur : liens de sa boutique et de ses produits (créés au besoin), clics hors robots sur 7 j / 30 j / total
create or replace function public.seller_short_links() returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare sid uuid;
begin
  select id into sid from sellers where owner_id = auth.uid() limit 1;
  if sid is null then raise exception 'Boutique introuvable'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object(
      'code', l.code, 'target_type', l.target_type, 'target_id', l.target_id, 'source', l.source, 'label', l.label,
      'title', case l.target_type when 'product' then (select p.title from products p where p.id::text = l.target_id) when 'shop' then (select s.name from sellers s where s.id = sid) end,
      'ref_no', case when l.target_type = 'product' then (select p.ref_no from products p where p.id::text = l.target_id) end,
      'is_active', l.is_active, 'created_at', l.created_at, 'total', l.click_count,
      'd7', (select count(*) from short_link_clicks k where k.link_id = l.id and not k.is_bot and k.clicked_at > now() - interval '7 days'),
      'd30', (select count(*) from short_link_clicks k where k.link_id = l.id and not k.is_bot and k.clicked_at > now() - interval '30 days'))
      order by l.click_count desc, l.created_at desc)
    from short_links l where l.seller_id = sid), '[]'::jsonb);
end $$;
grant execute on function public.seller_short_links() to authenticated;

-- admin : liens les plus cliqués et sources de trafic
create or replace function public.admin_short_links(_days integer default 30) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare since timestamptz := now() - make_interval(days => greatest(1, least(coalesce(_days, 30), 365)));
begin
  perform public.admin_guard('admin_short_links');
  return jsonb_build_object(
    'totals', (select jsonb_build_object('links', count(*), 'clicks', coalesce(sum(click_count), 0)) from short_links),
    'period_clicks', (select count(*) from short_link_clicks where clicked_at > since and not is_bot),
    'period_bots', (select count(*) from short_link_clicks where clicked_at > since and is_bot),
    'top', coalesce((select jsonb_agg(t order by (t->>'clicks')::int desc) from (
      select jsonb_build_object('code', l.code, 'target_type', l.target_type, 'source', l.source, 'label', l.label,
        'title', case l.target_type when 'product' then (select p.title from products p where p.id::text = l.target_id)
                                    when 'shop' then (select s.name from sellers s where s.id::text = l.target_id)
                                    when 'category' then (select c.name from categories c where c.id::text = l.target_id)
                                    else l.target_id end,
        'shop', (select s.name from sellers s where s.id = l.seller_id),
        'clicks', (select count(*) from short_link_clicks k where k.link_id = l.id and not k.is_bot and k.clicked_at > since),
        'total', l.click_count) t
      from short_links l order by (select count(*) from short_link_clicks k where k.link_id = l.id and not k.is_bot and k.clicked_at > since) desc, l.click_count desc limit 30) x), '[]'::jsonb),
    'sources', coalesce((select jsonb_agg(jsonb_build_object('source', src, 'clicks', n) order by n desc) from (
      select split_part(l.source, ':', 1) as src, count(*) as n from short_link_clicks k join short_links l on l.id = k.link_id
      where k.clicked_at > since and not k.is_bot group by 1) s), '[]'::jsonb),
    'navigation', coalesce((select jsonb_agg(jsonb_build_object('source', source, 'clicks', n) order by n desc) from (
      select source, count(*) as n from navigation_events where created_at > since group by 1) s), '[]'::jsonb));
end $$;
grant execute on function public.admin_short_links(integer) to authenticated;
