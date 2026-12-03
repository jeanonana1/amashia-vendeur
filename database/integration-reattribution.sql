-- =====================================================================================
-- Produit indisponible chez un vendeur : réattribution automatique de la ligne de commande.
--   * produits de référence (catalog_refs) : deux vendeurs vendent « le même produit » quand
--     leurs fiches sont rattachées à la même référence (confirmé par le vendeur ou l'admin) ;
--   * moteur unique côté serveur (idempotent, verrouillé), délais gérés par pg_cron ;
--   * soldes : jamais modifiés directement. L'ancienne ligne est annulée, une nouvelle ligne
--     est créée pour le nouveau vendeur (les soldes et commissions sont calculés à partir des lignes) ;
--   * client : aucune donnée de réattribution lisible (tables sans accès client), totaux inchangés.
-- Ajouts uniquement : aucune donnée supprimée.
-- =====================================================================================

create extension if not exists pg_trgm;

-- ---------------------------------------------------------------- Produits de référence
create table if not exists public.catalog_refs (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  brand text,
  category_slug text,
  subcategory_slug text,
  ean text,
  needs_review boolean not null default false,
  created_at timestamptz not null default now()
);
alter table public.products add column if not exists ref_id uuid references public.catalog_refs(id);
alter table public.products add column if not exists condition text not null default 'neuf';
alter table public.products add column if not exists warranty_months integer not null default 0;
alter table public.products add column if not exists ean text;
create index if not exists products_ref_idx on public.products(ref_id);
create index if not exists catalog_refs_title_trgm on public.catalog_refs using gin (lower(title) gin_trgm_ops);

-- chaque produit existant reçoit sa propre référence (rattachements ensuite proposés à l'admin)
do $$
declare p record; r uuid;
begin
  for p in select * from public.products where ref_id is null loop
    insert into public.catalog_refs (title, brand, category_slug, subcategory_slug, ean)
    values (p.title, p.brand, p.category_slug, p.subcategory_slug, p.ean) returning id into r;
    update public.products set ref_id = r where id = p.id;
  end loop;
end $$;

create or replace function public.trg_product_ref() returns trigger language plpgsql security definer set search_path to 'public' as $$
declare r uuid;
begin
  if new.ref_id is null then
    insert into catalog_refs (title, brand, category_slug, subcategory_slug, ean, needs_review)
    values (new.title, new.brand, new.category_slug, new.subcategory_slug, new.ean,
      exists (select 1 from catalog_refs c where c.category_slug = new.category_slug and similarity(lower(c.title), lower(new.title)) > 0.5))
    returning id into r;
    new.ref_id := r;
  end if;
  return new;
end $$;
drop trigger if exists product_ref on public.products;
create trigger product_ref before insert on public.products for each row execute function public.trg_product_ref();

-- ---------------------------------------------------------------- Lignes de commande
alter table public.order_items add column if not exists superseded boolean not null default false;   -- ligne remplacée (masquée au client)
alter table public.order_items add column if not exists client_unit_price_fcfa integer;               -- prix vu/payé par le client (si différent)
alter table public.order_items add column if not exists client_discount_fcfa integer;
alter table public.order_items add column if not exists stock_confirmed_at timestamptz;
alter table public.order_items add column if not exists stock_reminded_at timestamptz;

-- ---------------------------------------------------------------- Paramètres (admin)
create table if not exists public.reassign_settings (
  id integer primary key default 1 check (id = 1),
  enabled boolean not null default true,
  stock_confirm_min integer not null default 15,
  vendor_confirm_min integer not null default 10,
  customer_call_min integer not null default 30,
  call_attempts integer not null default 3,
  silent_delay_max_min integer not null default 60,
  max_candidates integer not null default 5,
  similar_price_pct integer not null default 40,
  penalty_fcfa integer not null default 0,
  suspend_rate_pct integer not null default 0,
  detour_pay_per_km integer not null default 0,
  courier_can_call boolean not null default false,
  image_similarity numeric not null default 0.85,
  updated_at timestamptz not null default now()
);
insert into public.reassign_settings (id) values (1) on conflict do nothing;

-- ---------------------------------------------------------------- Réattributions
create table if not exists public.order_item_reassignments (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders(id),
  order_item_id uuid not null references public.order_items(id),
  new_item_id uuid references public.order_items(id),
  origin_seller_id uuid references public.sellers(id),
  origin_product_id uuid references public.products(id),
  new_seller_id uuid references public.sellers(id),
  new_product_id uuid references public.products(id),
  reason text not null,
  comment text,
  photo_url text,
  reported_by text not null,               -- courier | seller | admin
  courier_id uuid references public.couriers(id),
  status text not null default 'searching', -- searching | awaiting_vendor | awaiting_price | awaiting_customer | confirmed | failed | cancelled
  kind text,                                -- silent | customer_approved | price_negotiated
  match_level integer,                      -- 1 même variante | 2 autre variante | 3 produit similaire
  quantity integer not null default 1,
  client_unit_price integer not null,
  new_unit_price integer,
  refund_fcfa integer not null default 0,
  delay_min integer,
  detour_km numeric,
  idem_key uuid unique,
  origin_seen_at timestamptz,
  new_seen_at timestamptz,
  contest_note text,
  contest_status text,                      -- pending | accepted | rejected
  note text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  confirmed_at timestamptz,
  failed_at timestamptz
);
-- une seule réattribution en cours par ligne de commande
create unique index if not exists reassign_one_active on public.order_item_reassignments(order_item_id)
  where status in ('searching', 'awaiting_vendor', 'awaiting_price', 'awaiting_customer');
create index if not exists reassign_order_idx on public.order_item_reassignments(order_id);

create table if not exists public.reassignment_candidates (
  id uuid primary key default gen_random_uuid(),
  reassignment_id uuid not null references public.order_item_reassignments(id),
  product_id uuid not null references public.products(id),
  seller_id uuid not null references public.sellers(id),
  rank integer not null,
  match_level integer not null,
  price integer not null,
  distance_km numeric,
  status text not null default 'pending',   -- pending | asked | accepted | refused | timeout | skipped
  asked_at timestamptz,
  expires_at timestamptz,
  answered_at timestamptz,
  unique (reassignment_id, product_id)
);
create index if not exists reassign_cand_seller on public.reassignment_candidates(seller_id, status);

create table if not exists public.customer_call_tasks (
  id uuid primary key default gen_random_uuid(),
  reassignment_id uuid not null references public.order_item_reassignments(id),
  order_id uuid not null references public.orders(id),
  kind text not null,                       -- approval | delay | cancellation
  script text,
  status text not null default 'open',      -- open | accepted | refused | unreachable | done
  attempts integer not null default 0,
  due_at timestamptz,
  note text,
  handled_by uuid,
  handled_at timestamptz,
  created_at timestamptz not null default now()
);

create table if not exists public.customer_refunds (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders(id),
  reassignment_id uuid references public.order_item_reassignments(id),
  amount integer not null check (amount > 0),
  method text not null default 'orange_money',  -- orange_money | mtn_momo | cash
  phone text,
  reason text,
  status text not null default 'pending',        -- pending | paid | cancelled
  tx_ref text,
  paid_by uuid,
  paid_at timestamptz,
  created_at timestamptz not null default now()
);
create unique index if not exists customer_refunds_one_per_reassign on public.customer_refunds(reassignment_id) where reassignment_id is not null and status <> 'cancelled';

create table if not exists public.vendor_penalties (
  id uuid primary key default gen_random_uuid(),
  seller_id uuid not null references public.sellers(id),
  reassignment_id uuid references public.order_item_reassignments(id),
  amount integer not null default 0,
  reason text,
  status text not null default 'active',    -- active | cancelled
  created_at timestamptz not null default now()
);

create table if not exists public.reassign_audit (
  id bigserial primary key,
  reassignment_id uuid references public.order_item_reassignments(id),
  actor uuid,
  actor_role text,
  action text not null,
  data jsonb,
  created_at timestamptz not null default now()
);

-- accès : aucune lecture/écriture directe hors admin (tout passe par les fonctions ci-dessous)
do $$
declare t text;
begin
  foreach t in array array['catalog_refs','reassign_settings','order_item_reassignments','reassignment_candidates','customer_call_tasks','customer_refunds','vendor_penalties','reassign_audit'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists "admin lecture" on public.%I', t);
    execute format('create policy "admin lecture" on public.%I for select using (public.is_admin())', t);
    execute format('revoke insert, update, delete on public.%I from anon, authenticated', t);
  end loop;
end $$;
-- les produits de référence sont publics (titre, marque, catégorie)
drop policy if exists "lecture publique" on public.catalog_refs;
create policy "lecture publique" on public.catalog_refs for select using (true);

-- ---------------------------------------------------------------- Triggers existants : mode réattribution
-- pendant une réattribution, le prix de la nouvelle ligne est fixé par le moteur (prix du vendeur ou prix client)
create or replace function public.enforce_order_item_price()
 returns trigger language plpgsql security definer set search_path to 'public' as $function$
declare p record;
begin
  select title, price_fcfa, seller_id into p from public.products where id = new.product_id;
  if p is null then raise exception 'Produit introuvable'; end if;
  if coalesce(current_setting('amachia.reassign', true), '') = 'on' then
    new.seller_id := p.seller_id;
    return new;
  end if;
  new.unit_price_fcfa := public.product_variant_price(new.product_id, new.color, new.size);
  new.product_title := p.title;
  new.seller_id := p.seller_id;
  return new;
end $function$;

-- statut verrouillé après ramassage : la réattribution (moteur serveur) peut annuler la ligne indisponible
create or replace function public.trg_item_status_guard()
 returns trigger language plpgsql security definer set search_path to 'public' as $function$
declare p int; rk_old int; rk_new int;
begin
  if new.seller_status is not distinct from old.seller_status then return new; end if;
  if coalesce(current_setting('amachia.reassign', true), '') = 'on' then return new; end if;
  p := courier_progress(new.order_id);
  if p = 0 then return new; end if;
  rk_old := case old.seller_status when 'pending' then 0 when 'preparing' then 1 when 'shipped' then 2 when 'delivered' then 3 else -1 end;
  rk_new := case new.seller_status when 'pending' then 0 when 'preparing' then 1 when 'shipped' then 2 when 'delivered' then 3 else -1 end;
  if p = 3 and new.seller_status <> 'delivered' then raise exception 'Commande livrée par le livreur : son statut est définitif et ne peut plus être modifié.'; end if;
  if new.seller_status = 'cancelled' or rk_new < rk_old or rk_new < p then
    raise exception 'Le livreur a déjà récupéré cette commande : son statut ne peut plus revenir en arrière.';
  end if;
  return new;
end $function$;

-- la notification générique « Nouvelle commande » est remplacée par celle du transfert
create or replace function public.notif_order_item()
 returns trigger language plpgsql security definer set search_path to 'public' as $function$
declare owner uuid; num text;
begin
  if coalesce(current_setting('amachia.reassign', true), '') = 'on' then return new; end if;
  select owner_id into owner from public.sellers where id = new.seller_id;
  select order_number into num from public.orders where id = new.order_id;
  perform public.notify_seller(owner, 'order', 'Nouvelle commande ' || coalesce(num, ''),
    new.quantity || ' × ' || left(new.product_title, 80) || ' — ' || public.fmt_fcfa(new.unit_price_fcfa * new.quantity), '/dashboard/commandes');
  return new;
end $function$;

-- totaux de la commande : la ligne remplacée ne compte plus, la nouvelle compte au prix vu par le client
-- (totaux identiques pour le client ; une ligne annulée faute de remplaçant ne compte plus non plus)
create or replace function public.recalc_order_totals()
 returns trigger language plpgsql security definer set search_path to 'public' as $function$
declare oid uuid; sub integer; disc integer;
begin
  oid := coalesce(new.order_id, old.order_id);
  select coalesce(sum(coalesce(client_unit_price_fcfa, unit_price_fcfa) * quantity), 0),
         coalesce(sum(coalesce(client_discount_fcfa, discount_fcfa) + platform_discount_fcfa), 0)
    into sub, disc
    from public.order_items
   where order_id = oid and not superseded;
  update public.orders set subtotal_fcfa = sub, discount_fcfa = disc,
    total_fcfa = greatest(0, sub + shipping_fee_fcfa - disc - coalesce(points_used, 0)) where id = oid;
  return null;
end $function$;

-- solde disponible du vendeur : pénalités actives déduites
create or replace function public.seller_available_balance(_seller uuid)
 returns integer language sql stable security definer set search_path to 'public' as $function$
  select (
    coalesce((select sum(public.item_net(oi.unit_price_fcfa, oi.quantity, oi.discount_fcfa)
                         - public.item_commission(oi.unit_price_fcfa, oi.quantity, oi.discount_fcfa, oi.commission_pct))
              from order_items oi join orders o on o.id = oi.order_id
              where oi.seller_id = _seller and oi.seller_status = 'delivered' and o.status <> 'Annulée'), 0)
    - coalesce((select sum(amount) from seller_withdrawals where seller_id = _seller and status in ('pending', 'paid')), 0)
    - coalesce((select sum(public.return_seller_cost(r)) from return_requests r where r.seller_id = _seller), 0)
    - coalesce((select sum(amount) from vendor_penalties vp where vp.seller_id = _seller and vp.status = 'active'), 0)
  )::int
$function$;

-- ---------------------------------------------------------------- Outils
create or replace function public.reassign_log(_r uuid, _action text, _data jsonb default null, _role text default null)
returns void language sql security definer set search_path to 'public' as $$
  insert into reassign_audit (reassignment_id, actor, actor_role, action, data) values (_r, auth.uid(), _role, _action, _data);
$$;

create or replace function public.km_between(_lat1 float8, _lng1 float8, _lat2 float8, _lng2 float8)
returns numeric language sql immutable as $$
  select case when _lat1 is null or _lat2 is null then null else
    round((6371 * 2 * asin(sqrt(power(sin(radians(_lat2 - _lat1) / 2), 2)
      + cos(radians(_lat1)) * cos(radians(_lat2)) * power(sin(radians(_lng2 - _lng1) / 2), 2))))::numeric, 1) end
$$;

-- la fiche `p` propose-t-elle la couleur et les options (« Taille : M · Stockage : 128 Go ») de la ligne commandée ?
create or replace function public.product_has_variant(_p uuid, _color text, _size text)
returns boolean language plpgsql stable security definer set search_path to 'public' as $$
declare p products; c text := lower(btrim(regexp_replace(coalesce(_color, ''), '\s*#[0-9a-fA-F]{3,8}$', ''))); part text; v text;
begin
  select * into p from products where id = _p;
  if p.id is null then return false; end if;
  if c <> '' and not exists (select 1 from jsonb_array_elements_text(coalesce(p.colors, '[]'::jsonb)) x
                             where lower(btrim(regexp_replace(x, '\s*#[0-9a-fA-F]{3,8}$', ''))) = c) then return false; end if;
  foreach part in array string_to_array(coalesce(_size, ''), '·') loop
    v := lower(btrim(split_part(part, ':', 2)));
    if v = '' then v := lower(btrim(part)); end if;
    if v = '' then continue; end if;
    if not exists (select 1 from jsonb_array_elements(case when jsonb_typeof(p.attributes) = 'array' then p.attributes else '[]'::jsonb end) a,
                     jsonb_array_elements_text(coalesce(a->'values', '[]'::jsonb)) val where lower(btrim(val)) = v)
       and not exists (select 1 from jsonb_array_elements_text(coalesce(p.sizes, '[]'::jsonb)) s where lower(btrim(s)) = v) then
      return false;
    end if;
  end loop;
  return true;
end $$;

-- ---------------------------------------------------------------- Recherche des remplaçants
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
               and similarity(lower(p.title), lower(op.title)) > 0.35
               and abs(p.price_fcfa - op.price_fcfa) <= op.price_fcfa * st.similar_price_pct / 100.0))
  ) x
  order by x.lvl, x.km nulls last, abs(x.price - r.client_unit_price), x.rating desc nulls last
  limit greatest(st.max_candidates, 1)
  on conflict do nothing;

  -- rang : niveau, distance, écart de prix, note du vendeur
  update reassignment_candidates rc set rank = q.rk
  from (select rc2.id, row_number() over (order by rc2.match_level, rc2.distance_km nulls last, abs(rc2.price - r.client_unit_price), s.rating desc nulls last) rk
        from reassignment_candidates rc2 join sellers s on s.id = rc2.seller_id where rc2.reassignment_id = _r) q
  where rc.id = q.id;
  get diagnostics n = row_count;
  perform reassign_log(_r, 'search', jsonb_build_object('candidates', n));
  return n;
end $$;

-- ---------------------------------------------------------------- Étapes
create or replace function public.reassign_next(_r uuid) returns void
language plpgsql security definer set search_path to 'public' as $$
declare r order_item_reassignments; cand reassignment_candidates; st reassign_settings; owner uuid; o orders; p products;
begin
  select * into r from order_item_reassignments where id = _r for update;
  if r.status not in ('searching', 'awaiting_vendor', 'awaiting_price') then return; end if;
  select * into st from reassign_settings where id = 1;
  select * into cand from reassignment_candidates where reassignment_id = _r and status = 'pending' order by rank limit 1;
  if cand.id is null then
    perform reassign_fail(_r, 'Aucun autre vendeur n''a ce produit disponible.');
    return;
  end if;
  update reassignment_candidates set status = 'asked', asked_at = now(), expires_at = now() + make_interval(mins => st.vendor_confirm_min) where id = cand.id;
  update order_item_reassignments set status = 'awaiting_vendor', new_seller_id = cand.seller_id, new_product_id = cand.product_id, match_level = cand.match_level, updated_at = now() where id = _r;
  select owner_id into owner from sellers where id = cand.seller_id;
  select * into o from orders where id = r.order_id;
  select * into p from products where id = cand.product_id;
  perform notify_seller(owner, 'reassign_request', 'Nouvelle commande à confirmer',
    format('%s × %s — un livreur arrive. Confirmez votre stock en moins de %s minutes.', r.quantity, left(p.title, 80), st.vendor_confirm_min), '/dashboard/commandes');
  perform reassign_log(_r, 'ask_vendor', jsonb_build_object('candidate', cand.id, 'seller', cand.seller_id, 'price', cand.price, 'level', cand.match_level));
end $$;

create or replace function public.reassign_fail(_r uuid, _why text) returns void
language plpgsql security definer set search_path to 'public' as $$
declare r order_item_reassignments; it order_items; o orders; paid int;
begin
  select * into r from order_item_reassignments where id = _r for update;
  if r.status in ('confirmed', 'failed', 'cancelled') then return; end if;
  select * into it from order_items where id = r.order_item_id for update;
  select * into o from orders where id = r.order_id;
  perform set_config('amachia.reassign', 'on', true);
  update order_items set seller_status = 'cancelled', superseded = true where id = it.id and seller_status <> 'cancelled';
  perform set_config('amachia.reassign', 'off', true);
  update order_item_reassignments set status = 'failed', failed_at = now(), note = _why, updated_at = now() where id = _r;
  -- remboursement intégral de l'article si le client a déjà payé (paiement mobile) ; à la livraison il paie simplement moins
  paid := coalesce(it.client_unit_price_fcfa, it.unit_price_fcfa) * it.quantity - coalesce(it.client_discount_fcfa, it.discount_fcfa) - coalesce(it.platform_discount_fcfa, 0);
  if paid > 0 and coalesce(o.payment_method, '') not ilike '%livraison%' then
    insert into customer_refunds (order_id, reassignment_id, amount, phone, reason)
    values (o.id, _r, paid, coalesce(nullif(o.payment_phone, ''), o.contact_phone), 'Article indisponible : remboursement intégral')
    on conflict do nothing;
    update order_item_reassignments set refund_fcfa = paid where id = _r;
  end if;
  insert into customer_call_tasks (reassignment_id, order_id, kind, script, due_at)
  values (_r, o.id, 'cancellation',
    format('Bonjour %s, ici le service client Amachia. Nous sommes désolés : l''article « %s » n''est plus disponible chez nos vendeurs. Il a été retiré de votre commande %s%s.',
      coalesce(nullif(split_part(btrim(o.full_name), ' ', 1), ''), ''), it.product_title, o.order_number,
      case when paid > 0 and coalesce(o.payment_method, '') not ilike '%livraison%' then format(' et vous serez remboursé de %s par paiement mobile', fmt_fcfa(paid)) else ' : vous ne paierez pas cet article à la livraison' end),
    now() + interval '2 hours');
  perform reassign_log(_r, 'failed', jsonb_build_object('why', _why, 'refund', paid));
end $$;

create or replace function public.reassign_confirm(_r uuid) returns void
language plpgsql security definer set search_path to 'public' as $$
declare r order_item_reassignments; it order_items; o orders; np products; st reassign_settings; cand reassignment_candidates;
  new_id uuid; price int; client_price int; refund int := 0; cod boolean; owner_old uuid; owner_new uuid; pen int; d deliveries;
begin
  select * into r from order_item_reassignments where id = _r for update;
  if r.status = 'confirmed' then return; end if;
  if r.status in ('failed', 'cancelled') then raise exception 'Cette réattribution est déjà terminée.'; end if;
  select * into it from order_items where id = r.order_item_id for update;
  select * into o from orders where id = r.order_id;
  select * into np from products where id = r.new_product_id for update;
  select * into st from reassign_settings where id = 1;
  select * into cand from reassignment_candidates where reassignment_id = _r and product_id = r.new_product_id;
  if np.stock < r.quantity then
    update reassignment_candidates set status = 'refused', answered_at = now() where id = cand.id;
    perform reassign_next(_r);
    return;
  end if;
  cod := coalesce(o.payment_method, '') ilike '%livraison%';
  client_price := r.client_unit_price;
  -- prix du nouveau vendeur, plafonné au prix payé par le client (jamais de supplément pour le client)
  price := least(coalesce(r.new_unit_price, cand.price), client_price);

  perform set_config('amachia.reassign', 'on', true);
  insert into order_items (order_id, product_id, seller_id, product_title, unit_price_fcfa, quantity, color, size, discount_fcfa, platform_discount_fcfa,
    seller_status, client_unit_price_fcfa, client_discount_fcfa, stock_confirmed_at)
  values (o.id, np.id, np.seller_id, np.title, price, r.quantity, it.color, it.size, 0, coalesce(it.platform_discount_fcfa, 0),
    'preparing', case when cod then price else client_price end, coalesce(it.client_discount_fcfa, it.discount_fcfa), now())
  returning id into new_id;
  update order_items set seller_status = 'cancelled', superseded = true where id = it.id;
  perform set_config('amachia.reassign', 'off', true);

  update products set stock = greatest(0, stock - r.quantity) where id = np.id;
  update products set stock = 0 where id = r.origin_product_id and r.reason in ('rupture', 'Rupture de stock');

  -- le nouveau vendeur est moins cher : la différence revient au client
  if price < client_price then
    refund := (client_price - price) * r.quantity;
    if not cod then
      insert into customer_refunds (order_id, reassignment_id, amount, phone, reason)
      values (o.id, _r, refund, coalesce(nullif(o.payment_phone, ''), o.contact_phone), 'Différence de prix rendue au client')
      on conflict do nothing;
    end if;
  end if;

  -- pénalité du vendeur d'origine (réglage admin ; 0 = aucune)
  pen := coalesce(st.penalty_fcfa, 0);
  if pen > 0 and r.reported_by <> 'admin' then
    insert into vendor_penalties (seller_id, reassignment_id, amount, reason) values (r.origin_seller_id, _r, pen, 'Produit indisponible au ramassage');
  end if;

  -- détour du livreur
  select * into d from deliveries where order_id = o.id and courier_id = r.courier_id order by assigned_at desc nulls last limit 1;
  if d.id is not null and coalesce(st.detour_pay_per_km, 0) > 0 and cand.distance_km is not null then
    update deliveries set courier_pay = coalesce(courier_pay, 0) + round(cand.distance_km * st.detour_pay_per_km)::int where id = d.id;
  end if;

  update reassignment_candidates set status = 'accepted', answered_at = coalesce(answered_at, now()) where id = cand.id;
  update reassignment_candidates set status = 'skipped' where reassignment_id = _r and status in ('pending', 'asked') and id <> cand.id;
  update order_item_reassignments set status = 'confirmed', confirmed_at = now(), new_item_id = new_id, new_unit_price = price,
    refund_fcfa = case when cod then 0 else refund end, detour_km = cand.distance_km,
    kind = coalesce(kind, case when match_level = 1 then 'silent' else 'customer_approved' end), updated_at = now()
  where id = _r;

  select owner_id into owner_old from sellers where id = r.origin_seller_id;
  select owner_id into owner_new from sellers where id = np.seller_id;
  perform notify_seller(owner_old, 'lost_sale', 'Vous avez perdu une vente',
    format('La commande %s (%s × %s, %s) a été transférée à un autre vendeur. Motif : %s.', o.order_number, r.quantity, left(it.product_title, 60),
      fmt_fcfa(it.unit_price_fcfa * r.quantity), lower(r.reason)), '/dashboard/ventes-perdues');
  perform notify_seller(owner_new, 'order', 'Commande transférée ' || o.order_number,
    format('%s × %s — %s. Un livreur arrive pour la récupérer.', r.quantity, left(np.title, 60), fmt_fcfa(price * r.quantity)), '/dashboard/commandes');
  perform reassign_log(_r, 'confirmed', jsonb_build_object('new_item', new_id, 'price', price, 'client_price', client_price, 'refund', refund, 'penalty', pen));
end $$;

-- après l'accord du vendeur : prix, puis accord du client si ce n'est pas la même variante
create or replace function public.reassign_after_vendor(_r uuid) returns void
language plpgsql security definer set search_path to 'public' as $$
declare r order_item_reassignments; cand reassignment_candidates; st reassign_settings; o orders; np products; op products; it order_items;
begin
  select * into r from order_item_reassignments where id = _r for update;
  select * into cand from reassignment_candidates where reassignment_id = _r and product_id = r.new_product_id;
  select * into st from reassign_settings where id = 1;
  -- vendeur plus cher que le prix payé par le client : le livreur l'appelle pour qu'il accepte le prix du client
  if r.new_unit_price is null and cand.price > r.client_unit_price then
    update order_item_reassignments set status = 'awaiting_price', updated_at = now() where id = _r;
    perform reassign_log(_r, 'awaiting_price', jsonb_build_object('vendor_price', cand.price, 'client_price', r.client_unit_price));
    return;
  end if;
  if r.match_level > 1 and r.kind is distinct from 'customer_approved' then
    select * into o from orders where id = r.order_id;
    select * into np from products where id = r.new_product_id;
    select * into op from products where id = r.origin_product_id;
    select * into it from order_items where id = r.order_item_id;
    update order_item_reassignments set status = 'awaiting_customer', updated_at = now() where id = _r;
    insert into customer_call_tasks (reassignment_id, order_id, kind, script, due_at)
    values (_r, o.id, 'approval',
      format('Bonjour %s, ici le service client Amachia, au sujet de votre commande %s. L''article « %s »%s n''est plus disponible. Nous pouvons vous livrer à la place « %s »%s, au même prix (%s), livré aujourd''hui. Cela vous convient-il ?',
        coalesce(nullif(split_part(btrim(o.full_name), ' ', 1), ''), ''), o.order_number, it.product_title,
        case when coalesce(it.color, '') <> '' then ' (' || regexp_replace(it.color, '\s*#[0-9a-fA-F]{3,8}$', '') || ')' else '' end,
        np.title, case when r.match_level = 2 then ' (autre variante)' else ' (produit similaire)' end,
        fmt_fcfa(r.client_unit_price * r.quantity)),
      now() + make_interval(mins => st.customer_call_min));
    perform reassign_log(_r, 'awaiting_customer');
    return;
  end if;
  perform reassign_confirm(_r);
  -- retard estimé (détour à ~20 km/h + 15 min de préparation) au-delà du seuil : le client est appelé pour être informé
  if coalesce(cand.distance_km, 0) * 3 + 15 > st.silent_delay_max_min then
    select * into o from orders where id = r.order_id;
    update order_item_reassignments set delay_min = round(coalesce(cand.distance_km, 0) * 3 + 15) where id = _r;
    insert into customer_call_tasks (reassignment_id, order_id, kind, script, due_at)
    values (_r, o.id, 'delay', format('Bonjour %s, ici le service client Amachia. Votre commande %s arrivera avec environ %s minutes de retard. Merci de votre patience.',
      coalesce(nullif(split_part(btrim(o.full_name), ' ', 1), ''), ''), o.order_number, round(coalesce(cand.distance_km, 0) * 3 + 15)), now() + interval '30 minutes');
  end if;
end $$;

-- ---------------------------------------------------------------- Point d'entrée unique
create or replace function public.reassign_start(_item uuid, _reason text, _comment text, _photo text, _by text, _courier uuid, _key uuid)
returns uuid language plpgsql security definer set search_path to 'public' as $$
declare it order_items; o orders; existing uuid; rid uuid; st reassign_settings; n int;
begin
  if _key is not null then
    select id into existing from order_item_reassignments where idem_key = _key;
    if existing is not null then return existing; end if;
  end if;
  select * into it from order_items where id = _item for update;
  if it.id is null then raise exception 'Article introuvable.'; end if;
  if it.seller_status in ('cancelled', 'delivered') or it.superseded then raise exception 'Cet article ne peut plus être remplacé.'; end if;
  select id into existing from order_item_reassignments where order_item_id = _item and status in ('searching', 'awaiting_vendor', 'awaiting_price', 'awaiting_customer');
  if existing is not null then return existing; end if;
  if coalesce(btrim(_reason), '') = '' then raise exception 'Motif obligatoire.'; end if;
  if _reason in ('Produit abîmé', 'Produit non conforme') and coalesce(_photo, '') = '' then raise exception 'Photo obligatoire pour ce motif.'; end if;
  select * into st from reassign_settings where id = 1;
  select * into o from orders where id = it.order_id;
  insert into order_item_reassignments (order_id, order_item_id, origin_seller_id, origin_product_id, reason, comment, photo_url, reported_by, courier_id,
    quantity, client_unit_price, idem_key)
  values (o.id, it.id, it.seller_id, it.product_id, _reason, nullif(btrim(coalesce(_comment, '')), ''), _photo, _by, _courier,
    it.quantity, coalesce(it.client_unit_price_fcfa, it.unit_price_fcfa), _key)
  returning id into rid;
  perform reassign_log(rid, 'start', jsonb_build_object('reason', _reason, 'by', _by), _by);
  if _reason ilike 'rupture%' then update products set stock = 0 where id = it.product_id; end if;
  if not st.enabled then
    update order_item_reassignments set status = 'searching', note = 'Réattribution automatique désactivée : à traiter par l''admin' where id = rid;
    return rid;
  end if;
  n := reassign_search(rid);
  perform reassign_next(rid);
  return rid;
end $$;

-- ---------------------------------------------------------------- Livreur
create or replace function public.courier_report_unavailable(_item uuid, _reason text, _comment text default null, _photo text default null, _key uuid default null)
returns uuid language plpgsql security definer set search_path to 'public' as $$
declare c couriers; it order_items;
begin
  c := current_courier();
  if c.id is null then raise exception 'Accès réservé aux livreurs.' using errcode = '42501'; end if;
  select * into it from order_items where id = _item;
  if not exists (select 1 from deliveries d where d.order_id = it.order_id and d.courier_id = c.id and d.status in ('assigned', 'picked_up', 'in_transit')) then
    raise exception 'Cette commande ne vous est pas attribuée.' using errcode = '42501';
  end if;
  return reassign_start(_item, _reason, _comment, _photo, 'courier', c.id, _key);
end $$;

-- état des réattributions d'une commande pour le livreur (aucune donnée client sensible)
create or replace function public.courier_reassign_status(_order uuid) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare c couriers;
begin
  c := current_courier();
  if c.id is null or not exists (select 1 from deliveries d where d.order_id = _order and d.courier_id = c.id) then
    raise exception 'Cette commande ne vous est pas attribuée.' using errcode = '42501';
  end if;
  return (select coalesce(jsonb_agg(jsonb_build_object(
      'id', r.id, 'item_id', r.order_item_id, 'title', it.product_title, 'qty', r.quantity, 'color', it.color, 'size', it.size,
      'reason', r.reason, 'status', r.status, 'match_level', r.match_level, 'client_price', r.client_unit_price, 'note', r.note,
      'created_at', r.created_at, 'updated_at', r.updated_at,
      'candidates', (select coalesce(jsonb_agg(jsonb_build_object('id', rc.id, 'shop', s.name, 'district', sp.neighborhood, 'distance_km', rc.distance_km,
            'price', rc.price, 'status', rc.status, 'level', rc.match_level, 'expires_at', rc.expires_at) order by rc.rank), '[]'::jsonb)
          from reassignment_candidates rc join sellers s on s.id = rc.seller_id left join seller_profiles sp on sp.id = s.owner_id
          where rc.reassignment_id = r.id),
      'current', (select jsonb_build_object('shop', s.name, 'phone', coalesce(nullif(sp.phone, ''), nullif(s2.phone, '')), 'address', coalesce(s.pickup_address, sp.neighborhood, s.city),
            'district', sp.neighborhood, 'city', coalesce(sp.city, s.city), 'lat', s.pickup_lat, 'lng', s.pickup_lng, 'product', p.title, 'price', rc.price,
            'image', (select v from jsonb_array_elements_text(coalesce(p.images, '[]'::jsonb)) v where v ~ '^https?://' limit 1))
          from reassignment_candidates rc join sellers s on s.id = rc.seller_id left join seller_profiles sp on sp.id = s.owner_id
          left join lateral (select null::text phone) s2 on true
          join products p on p.id = rc.product_id
          where rc.reassignment_id = r.id and rc.product_id = r.new_product_id)
    ) order by r.created_at desc), '[]'::jsonb)
    from order_item_reassignments r join order_items it on it.id = r.order_item_id
    where r.order_id = _order and (r.courier_id = c.id or r.courier_id is null) and r.created_at > now() - interval '2 days');
end $$;

-- le vendeur était plus cher que le prix du client : après l'appel du livreur, accepte-t-il le prix du client ?
create or replace function public.courier_price_decision(_r uuid, _agreed boolean) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare c couriers; r order_item_reassignments;
begin
  c := current_courier();
  select * into r from order_item_reassignments where id = _r for update;
  if c.id is null or r.courier_id is distinct from c.id then raise exception 'Accès refusé.' using errcode = '42501'; end if;
  if r.status <> 'awaiting_price' then return jsonb_build_object('status', r.status); end if;
  if _agreed then
    update order_item_reassignments set new_unit_price = r.client_unit_price, kind = case when r.match_level = 1 then 'price_negotiated' else kind end where id = _r;
    perform reassign_log(_r, 'price_agreed', null, 'courier');
    perform reassign_after_vendor(_r);
  else
    update reassignment_candidates set status = 'refused', answered_at = now() where reassignment_id = _r and product_id = r.new_product_id;
    perform reassign_log(_r, 'price_refused', null, 'courier');
    update order_item_reassignments set status = 'searching' where id = _r;
    perform reassign_next(_r);
  end if;
  return jsonb_build_object('status', (select status from order_item_reassignments where id = _r));
end $$;

-- ---------------------------------------------------------------- Vendeur
create or replace function public.seller_report_unavailable(_item uuid, _reason text default 'Rupture de stock', _key uuid default null)
returns uuid language plpgsql security definer set search_path to 'public' as $$
declare it order_items;
begin
  select * into it from order_items where id = _item;
  if it.id is null or it.seller_id not in (select my_seller_ids()) then raise exception 'Accès refusé.' using errcode = '42501'; end if;
  return reassign_start(_item, coalesce(nullif(_reason, ''), 'Rupture de stock'), 'Signalé par le vendeur', null, 'seller',
    (select d.courier_id from deliveries d where d.order_id = it.order_id order by d.assigned_at desc nulls last limit 1), _key);
end $$;

create or replace function public.seller_confirm_stock(_item uuid) returns void
language plpgsql security definer set search_path to 'public' as $$
begin
  update order_items set stock_confirmed_at = coalesce(stock_confirmed_at, now())
   where id = _item and seller_id in (select my_seller_ids());
  if not found then raise exception 'Accès refusé.' using errcode = '42501'; end if;
end $$;

-- demandes à confirmer, ventes perdues non lues, fiabilité
create or replace function public.seller_reassign_inbox() returns jsonb
language sql stable security definer set search_path to 'public' as $$
  select jsonb_build_object(
    'requests', (select coalesce(jsonb_agg(jsonb_build_object('id', rc.id, 'title', p.title, 'qty', r.quantity,
        'color', regexp_replace(coalesce(it.color, ''), '\s*#[0-9a-fA-F]{3,8}$', ''), 'size', it.size,
        'client_price', r.client_unit_price, 'your_price', rc.price, 'expires_at', rc.expires_at,
        'image', (select v from jsonb_array_elements_text(coalesce(p.images, '[]'::jsonb)) v where v ~ '^https?://' limit 1),
        'order_number', mask_order_number(o.order_number)) order by rc.asked_at), '[]'::jsonb)
      from reassignment_candidates rc join order_item_reassignments r on r.id = rc.reassignment_id
      join products p on p.id = rc.product_id join order_items it on it.id = r.order_item_id join orders o on o.id = r.order_id
      where rc.seller_id in (select my_seller_ids()) and rc.status = 'asked' and rc.expires_at > now()),
    'lost', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'order_number', o.order_number, 'title', it.product_title, 'qty', r.quantity,
        'amount', it.unit_price_fcfa * r.quantity, 'reason', r.reason, 'at', r.confirmed_at,
        'penalty', (select coalesce(sum(amount), 0) from vendor_penalties vp where vp.reassignment_id = r.id and vp.status = 'active')) order by r.confirmed_at), '[]'::jsonb)
      from order_item_reassignments r join order_items it on it.id = r.order_item_id join orders o on o.id = r.order_id
      where r.origin_seller_id in (select my_seller_ids()) and r.status in ('confirmed', 'failed') and r.origin_seen_at is null and r.reported_by <> 'seller'));
$$;

create or replace function public.seller_reassign_answer(_cand uuid, _has boolean) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare rc reassignment_candidates; r order_item_reassignments;
begin
  select * into rc from reassignment_candidates where id = _cand for update;
  if rc.id is null or rc.seller_id not in (select my_seller_ids()) then raise exception 'Accès refusé.' using errcode = '42501'; end if;
  select * into r from order_item_reassignments where id = rc.reassignment_id for update;
  if rc.status <> 'asked' or rc.expires_at < now() or r.status <> 'awaiting_vendor' or r.new_product_id <> rc.product_id then
    return jsonb_build_object('ok', false, 'message', 'Cette demande a expiré ou a déjà été traitée.');
  end if;
  update reassignment_candidates set status = case when _has then 'accepted' else 'refused' end, answered_at = now() where id = _cand;
  perform reassign_log(r.id, case when _has then 'vendor_yes' else 'vendor_no' end, jsonb_build_object('candidate', _cand), 'seller');
  if _has then
    perform reassign_after_vendor(r.id);
  else
    update products set stock = 0 where id = rc.product_id;
    update order_item_reassignments set status = 'searching' where id = r.id;
    perform reassign_next(r.id);
  end if;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.seller_lost_seen(_r uuid) returns void
language sql security definer set search_path to 'public' as $$
  update order_item_reassignments set origin_seen_at = now() where id = _r and origin_seller_id in (select my_seller_ids());
$$;

create or replace function public.seller_contest(_r uuid, _note text) returns void
language plpgsql security definer set search_path to 'public' as $$
begin
  update order_item_reassignments set contest_note = left(btrim(_note), 1000), contest_status = 'pending', updated_at = now()
   where id = _r and origin_seller_id in (select my_seller_ids()) and contest_status is null;
  if not found then raise exception 'Contestation impossible.'; end if;
  perform reassign_log(_r, 'contest', jsonb_build_object('note', _note), 'seller');
end $$;

create or replace function public.seller_lost_sales() returns jsonb
language sql stable security definer set search_path to 'public' as $$
  select jsonb_build_object(
    'items', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'order_number', o.order_number, 'title', it.product_title, 'qty', r.quantity,
        'amount', it.unit_price_fcfa * r.quantity, 'reason', r.reason, 'reported_by', r.reported_by, 'at', coalesce(r.confirmed_at, r.failed_at, r.created_at),
        'status', r.status, 'contest_status', r.contest_status, 'contest_note', r.contest_note,
        'penalty', (select coalesce(sum(amount), 0) from vendor_penalties vp where vp.reassignment_id = r.id and vp.status = 'active')) order by r.created_at desc), '[]'::jsonb)
      from order_item_reassignments r join order_items it on it.id = r.order_item_id join orders o on o.id = r.order_id
      where r.origin_seller_id in (select my_seller_ids()) and r.status in ('confirmed', 'failed')),
    'received', (select count(*) from order_item_reassignments r where r.new_seller_id in (select my_seller_ids()) and r.status = 'confirmed'),
    'rate_30d', (select case when count(*) = 0 then 0 else round(100.0 * count(*) filter (where exists (
          select 1 from order_item_reassignments r where r.order_item_id = i.id and r.reported_by <> 'admin')) / count(*), 1) end
        from order_items i where i.seller_id in (select my_seller_ids()) and i.created_at > now() - interval '30 days'));
$$;

-- ---------------------------------------------------------------- Admin
create or replace function public.admin_reassign_list(_scope text default 'open') returns jsonb
language plpgsql security definer set search_path to 'public' as $$
begin
  perform admin_guard('admin_reassign_list');
  return jsonb_build_object(
    'stats', (select jsonb_build_object(
        'searching', count(*) filter (where status = 'searching'), 'awaiting_vendor', count(*) filter (where status = 'awaiting_vendor'),
        'awaiting_price', count(*) filter (where status = 'awaiting_price'), 'awaiting_customer', count(*) filter (where status = 'awaiting_customer'),
        'confirmed', count(*) filter (where status = 'confirmed'), 'failed', count(*) filter (where status = 'failed'),
        'saved_fcfa', coalesce(sum(new_unit_price * quantity) filter (where status = 'confirmed'), 0),
        'success_rate', case when count(*) filter (where status in ('confirmed', 'failed')) = 0 then null
          else round(100.0 * count(*) filter (where status = 'confirmed') / count(*) filter (where status in ('confirmed', 'failed')), 1) end)
      from order_item_reassignments where created_at > now() - interval '30 days'),
    'cases', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'order_number', o.order_number, 'title', it.product_title, 'qty', r.quantity,
        'reason', r.reason, 'reported_by', r.reported_by, 'status', r.status, 'match_level', r.match_level, 'client_price', r.client_unit_price,
        'new_price', r.new_unit_price, 'refund', r.refund_fcfa, 'origin', so.name, 'new_seller', sn.name, 'created_at', r.created_at, 'updated_at', r.updated_at,
        'contest_status', r.contest_status) order by r.created_at desc), '[]'::jsonb)
      from order_item_reassignments r join orders o on o.id = r.order_id join order_items it on it.id = r.order_item_id
      left join sellers so on so.id = r.origin_seller_id left join sellers sn on sn.id = r.new_seller_id
      where case _scope when 'open' then r.status in ('searching', 'awaiting_vendor', 'awaiting_price', 'awaiting_customer') or r.contest_status = 'pending'
                        else r.created_at > now() - interval '90 days' end),
    'calls', (select coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'reassignment_id', t.reassignment_id, 'order_number', o.order_number, 'kind', t.kind,
        'script', t.script, 'status', t.status, 'attempts', t.attempts, 'due_at', t.due_at, 'customer', o.full_name,
        'phone', coalesce(nullif(o.contact_phone, ''), o.payment_phone), 'created_at', t.created_at) order by t.due_at), '[]'::jsonb)
      from customer_call_tasks t join orders o on o.id = t.order_id where t.status = 'open'),
    'unconfirmed', (select coalesce(jsonb_agg(jsonb_build_object('item_id', i.id, 'order_number', o.order_number, 'title', i.product_title, 'seller', s.name,
        'since', i.created_at) order by i.created_at), '[]'::jsonb)
      from order_items i join orders o on o.id = i.order_id join sellers s on s.id = i.seller_id, reassign_settings st
      where st.id = 1 and i.seller_status in ('pending', 'preparing') and not i.superseded and i.stock_confirmed_at is null
        and i.created_at < now() - make_interval(mins => st.stock_confirm_min * 2) and i.created_at > now() - interval '3 days' and o.status <> 'Annulée'),
    'sellers', (select coalesce(jsonb_agg(x order by (x->>'lost')::int desc), '[]'::jsonb) from (
        select jsonb_build_object('seller', s.name, 'lost', count(*) filter (where r.origin_seller_id = s.id),
          'contests', count(*) filter (where r.origin_seller_id = s.id and r.contest_status is not null),
          'orders_30d', (select count(*) from order_items i where i.seller_id = s.id and i.created_at > now() - interval '30 days')) x
        from sellers s join order_item_reassignments r on r.origin_seller_id = s.id and r.created_at > now() - interval '30 days'
        group by s.id, s.name) q));
end $$;

create or replace function public.admin_reassign_detail(_r uuid) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
begin
  perform admin_guard('admin_reassign_detail');
  return (select jsonb_build_object('case', to_jsonb(r) || jsonb_build_object('order_number', o.order_number, 'title', it.product_title, 'color', it.color, 'size', it.size,
        'origin', so.name, 'new_seller', sn.name, 'courier', c.full_name, 'courier_lat', c.last_lat, 'courier_lng', c.last_lng),
      'candidates', (select coalesce(jsonb_agg(jsonb_build_object('id', rc.id, 'shop', s.name, 'product', p.title, 'price', rc.price, 'level', rc.match_level,
          'distance_km', rc.distance_km, 'status', rc.status, 'asked_at', rc.asked_at, 'answered_at', rc.answered_at) order by rc.rank), '[]'::jsonb)
        from reassignment_candidates rc join sellers s on s.id = rc.seller_id join products p on p.id = rc.product_id where rc.reassignment_id = r.id),
      'calls', (select coalesce(jsonb_agg(to_jsonb(t) order by t.created_at), '[]'::jsonb) from customer_call_tasks t where t.reassignment_id = r.id),
      'refunds', (select coalesce(jsonb_agg(to_jsonb(f) order by f.created_at), '[]'::jsonb) from customer_refunds f where f.reassignment_id = r.id),
      'penalties', (select coalesce(jsonb_agg(to_jsonb(v) order by v.created_at), '[]'::jsonb) from vendor_penalties v where v.reassignment_id = r.id),
      'audit', (select coalesce(jsonb_agg(jsonb_build_object('action', a.action, 'role', a.actor_role, 'data', a.data, 'at', a.created_at) order by a.id), '[]'::jsonb)
        from reassign_audit a where a.reassignment_id = r.id))
    from order_item_reassignments r join orders o on o.id = r.order_id join order_items it on it.id = r.order_item_id
    left join sellers so on so.id = r.origin_seller_id left join sellers sn on sn.id = r.new_seller_id left join couriers c on c.id = r.courier_id
    where r.id = _r);
end $$;

-- résultat d'un appel client : la suite est déclenchée immédiatement
create or replace function public.admin_call_result(_task uuid, _result text, _note text default null) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare t customer_call_tasks; st reassign_settings;
begin
  perform admin_guard('admin_call_result');
  select * into t from customer_call_tasks where id = _task for update;
  if t.id is null or t.status <> 'open' then raise exception 'Appel déjà traité.'; end if;
  select * into st from reassign_settings where id = 1;
  if _result = 'unreachable' then
    update customer_call_tasks set attempts = attempts + 1, note = coalesce(_note, note), handled_by = auth.uid(), handled_at = now() where id = _task;
    perform reassign_log(t.reassignment_id, 'call_unreachable', jsonb_build_object('attempt', t.attempts + 1), 'admin');
    if t.kind = 'approval' and t.attempts + 1 >= st.call_attempts then
      update customer_call_tasks set status = 'unreachable' where id = _task;
      perform reassign_fail(t.reassignment_id, 'Client injoignable après ' || st.call_attempts || ' appels.');
    elsif t.kind <> 'approval' and t.attempts + 1 >= st.call_attempts then
      update customer_call_tasks set status = 'unreachable' where id = _task;
    end if;
  elsif _result = 'accepted' then
    update customer_call_tasks set status = 'accepted', note = _note, handled_by = auth.uid(), handled_at = now() where id = _task;
    perform reassign_log(t.reassignment_id, 'customer_yes', jsonb_build_object('note', _note), 'admin');
    if t.kind = 'approval' then
      update order_item_reassignments set kind = 'customer_approved' where id = t.reassignment_id;
      perform reassign_confirm(t.reassignment_id);
    end if;
  elsif _result = 'refused' then
    update customer_call_tasks set status = 'refused', note = _note, handled_by = auth.uid(), handled_at = now() where id = _task;
    perform reassign_log(t.reassignment_id, 'customer_no', jsonb_build_object('note', _note), 'admin');
    if t.kind = 'approval' then perform reassign_fail(t.reassignment_id, 'Le client a refusé le remplacement.'); end if;
  elsif _result = 'done' then
    update customer_call_tasks set status = 'done', note = _note, handled_by = auth.uid(), handled_at = now() where id = _task;
  else raise exception 'Résultat inconnu.';
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- actions manuelles : mêmes fonctions que l'automatique
create or replace function public.admin_reassign_action(_r uuid, _action text, _data jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare r order_item_reassignments; p products; st reassign_settings;
begin
  perform admin_guard('admin_reassign_action');
  select * into r from order_item_reassignments where id = _r for update;
  if r.id is null then raise exception 'Cas introuvable.'; end if;
  perform reassign_log(_r, 'admin_' || _action, _data, 'admin');
  if _action = 'next' then
    update reassignment_candidates set status = 'skipped' where reassignment_id = _r and status = 'asked';
    update order_item_reassignments set status = 'searching' where id = _r;
    perform reassign_next(_r);
  elsif _action = 'research' then
    perform reassign_search(_r);
    if r.status = 'searching' then perform reassign_next(_r); end if;
  elsif _action = 'force' then
    select * into p from products where id = (_data->>'product_id')::uuid;
    if p.id is null then raise exception 'Produit introuvable.'; end if;
    update reassignment_candidates set status = 'skipped' where reassignment_id = _r and status in ('pending', 'asked');
    insert into reassignment_candidates (reassignment_id, product_id, seller_id, rank, match_level, price, status, asked_at, answered_at)
    values (_r, p.id, p.seller_id, 0, coalesce((_data->>'level')::int, 1), coalesce((_data->>'price')::int, product_variant_price(p.id, null, null)), 'accepted', now(), now())
    on conflict (reassignment_id, product_id) do update set status = 'accepted', answered_at = now();
    update order_item_reassignments set new_product_id = p.id, new_seller_id = p.seller_id, match_level = coalesce((_data->>'level')::int, 1),
      new_unit_price = least(coalesce((_data->>'price')::int, r.client_unit_price), r.client_unit_price), kind = 'customer_approved', status = 'awaiting_vendor' where id = _r;
    perform reassign_confirm(_r);
  elsif _action = 'confirm' then
    update order_item_reassignments set kind = coalesce(kind, 'customer_approved') where id = _r;
    perform reassign_confirm(_r);
  elsif _action = 'fail' then
    perform reassign_fail(_r, coalesce(_data->>'note', 'Annulé par l''admin.'));
  elsif _action = 'cancel' then
    -- l'article reste chez le vendeur d'origine (fausse alerte)
    if r.status in ('confirmed', 'failed') then raise exception 'Cas déjà terminé.'; end if;
    update reassignment_candidates set status = 'skipped' where reassignment_id = _r and status in ('pending', 'asked');
    update order_item_reassignments set status = 'cancelled', note = coalesce(_data->>'note', 'Annulé par l''admin'), updated_at = now() where id = _r;
  elsif _action = 'contest' then
    update order_item_reassignments set contest_status = case when (_data->>'accept')::boolean then 'accepted' else 'rejected' end where id = _r;
    if (_data->>'accept')::boolean then update vendor_penalties set status = 'cancelled' where reassignment_id = _r; end if;
  elsif _action = 'penalty' then
    if (_data->>'id') is not null then
      update vendor_penalties set amount = greatest(0, coalesce((_data->>'amount')::int, amount)),
        status = coalesce(_data->>'status', status) where id = (_data->>'id')::uuid and reassignment_id = _r;
    else
      insert into vendor_penalties (seller_id, reassignment_id, amount, reason) values (r.origin_seller_id, _r, greatest(0, (_data->>'amount')::int), coalesce(_data->>'reason', 'Pénalité ajoutée par l''admin'));
    end if;
  else raise exception 'Action inconnue.';
  end if;
  return admin_reassign_detail(_r);
end $$;

create or replace function public.admin_reassign_settings(_s jsonb default null) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare st reassign_settings;
begin
  perform admin_guard('admin_reassign_settings');
  if _s is not null then
    update reassign_settings set
      enabled = coalesce((_s->>'enabled')::boolean, enabled),
      stock_confirm_min = greatest(1, coalesce((_s->>'stock_confirm_min')::int, stock_confirm_min)),
      vendor_confirm_min = greatest(1, coalesce((_s->>'vendor_confirm_min')::int, vendor_confirm_min)),
      customer_call_min = greatest(1, coalesce((_s->>'customer_call_min')::int, customer_call_min)),
      call_attempts = greatest(1, coalesce((_s->>'call_attempts')::int, call_attempts)),
      silent_delay_max_min = greatest(0, coalesce((_s->>'silent_delay_max_min')::int, silent_delay_max_min)),
      max_candidates = least(10, greatest(1, coalesce((_s->>'max_candidates')::int, max_candidates))),
      similar_price_pct = least(100, greatest(0, coalesce((_s->>'similar_price_pct')::int, similar_price_pct))),
      penalty_fcfa = greatest(0, coalesce((_s->>'penalty_fcfa')::int, penalty_fcfa)),
      suspend_rate_pct = least(100, greatest(0, coalesce((_s->>'suspend_rate_pct')::int, suspend_rate_pct))),
      detour_pay_per_km = greatest(0, coalesce((_s->>'detour_pay_per_km')::int, detour_pay_per_km)),
      courier_can_call = coalesce((_s->>'courier_can_call')::boolean, courier_can_call),
      image_similarity = least(1, greatest(0, coalesce((_s->>'image_similarity')::numeric, image_similarity))),
      updated_at = now()
    where id = 1;
  end if;
  select * into st from reassign_settings where id = 1;
  return to_jsonb(st);
end $$;

-- remboursements clients (paiement mobile, envoyés depuis l'admin)
create or replace function public.admin_refunds(_status text default 'pending') returns jsonb
language plpgsql security definer set search_path to 'public' as $$
begin
  perform admin_guard('admin_refunds');
  return jsonb_build_object(
    'totals', (select jsonb_build_object('pending', coalesce(sum(amount) filter (where status = 'pending'), 0), 'pending_count', count(*) filter (where status = 'pending'),
        'paid_30d', coalesce(sum(amount) filter (where status = 'paid' and paid_at > now() - interval '30 days'), 0)) from customer_refunds),
    'items', (select coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'order_number', o.order_number, 'customer', o.full_name, 'phone', f.phone,
        'payment_method', o.payment_method, 'amount', f.amount, 'method', f.method, 'reason', f.reason, 'status', f.status, 'tx_ref', f.tx_ref,
        'created_at', f.created_at, 'paid_at', f.paid_at) order by f.created_at desc), '[]'::jsonb)
      from customer_refunds f join orders o on o.id = f.order_id
      where _status = 'all' or f.status = _status));
end $$;

create or replace function public.admin_refund_update(_id uuid, _status text, _tx text default null, _method text default null, _phone text default null) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare f customer_refunds;
begin
  perform admin_guard('admin_refund_update');
  select * into f from customer_refunds where id = _id for update;
  if f.id is null then raise exception 'Remboursement introuvable.'; end if;
  if f.status = 'paid' then raise exception 'Ce remboursement a déjà été payé.'; end if;
  if _status = 'paid' and coalesce(btrim(_tx), '') = '' then raise exception 'Saisissez la référence de la transaction de paiement mobile.'; end if;
  update customer_refunds set status = _status, tx_ref = coalesce(nullif(btrim(_tx), ''), tx_ref), method = coalesce(_method, method),
    phone = coalesce(nullif(btrim(_phone), ''), phone),
    paid_by = case when _status = 'paid' then auth.uid() end, paid_at = case when _status = 'paid' then now() end
  where id = _id;
  if f.reassignment_id is not null then perform reassign_log(f.reassignment_id, 'refund_' || _status, jsonb_build_object('amount', f.amount, 'tx', _tx), 'admin'); end if;
  return admin_refunds('all');
end $$;

-- produits de référence à vérifier : fiches proches chez des vendeurs différents
create or replace function public.admin_catalog_review() returns jsonb
language plpgsql security definer set search_path to 'public' as $$
begin
  perform admin_guard('admin_catalog_review');
  return (select coalesce(jsonb_agg(x order by (x->>'score')::numeric desc), '[]'::jsonb) from (
    select jsonb_build_object('a_id', a.id, 'a_title', a.title, 'a_seller', sa.name, 'a_price', a.price_fcfa, 'a_ref', a.ref_id,
      'b_id', b.id, 'b_title', b.title, 'b_seller', sb.name, 'b_price', b.price_fcfa, 'b_ref', b.ref_id,
      'score', round(similarity(lower(a.title), lower(b.title))::numeric, 2)) x
    from products a join products b on a.id < b.id and a.seller_id <> b.seller_id and a.ref_id is distinct from b.ref_id
      and a.subcategory_slug = b.subcategory_slug and similarity(lower(a.title), lower(b.title)) > 0.45
    join sellers sa on sa.id = a.seller_id join sellers sb on sb.id = b.seller_id
    limit 100) q);
end $$;

create or replace function public.admin_catalog_link(_product uuid, _ref uuid) returns void
language plpgsql security definer set search_path to 'public' as $$
begin
  perform admin_guard('admin_catalog_link');
  update products set ref_id = _ref where id = _product;
  update catalog_refs set needs_review = false where id = _ref;
end $$;

-- site vendeur : références proches pour « Ce produit ressemble à X. Est-ce le même ? »
create or replace function public.seller_ref_suggestions(_title text, _category text default null) returns jsonb
language sql stable security definer set search_path to 'public' as $$
  select coalesce(jsonb_agg(x), '[]'::jsonb) from (
    select jsonb_build_object('ref_id', c.id, 'title', c.title, 'brand', c.brand, 'score', round(similarity(lower(c.title), lower(_title))::numeric, 2),
      'image', (select v from products p, jsonb_array_elements_text(coalesce(p.images, '[]'::jsonb)) v where p.ref_id = c.id and v ~ '^https?://' limit 1),
      'variants', (select coalesce(jsonb_agg(distinct col), '[]'::jsonb) from products p, jsonb_array_elements_text(coalesce(p.colors, '[]'::jsonb)) col where p.ref_id = c.id)) x
    from catalog_refs c
    where length(coalesce(_title, '')) >= 4 and similarity(lower(c.title), lower(_title)) > 0.4
      and (_category is null or c.category_slug = _category)
      and exists (select 1 from products p where p.ref_id = c.id and p.is_published and p.seller_id not in (select my_seller_ids()))
    order by similarity(lower(c.title), lower(_title)) desc limit 3) q;
$$;

create or replace function public.seller_link_ref(_product uuid, _ref uuid) returns void
language plpgsql security definer set search_path to 'public' as $$
begin
  update products set ref_id = _ref where id = _product and seller_id in (select my_seller_ids());
  if not found then raise exception 'Accès refusé.' using errcode = '42501'; end if;
end $$;

-- ---------------------------------------------------------------- Délais (pg_cron, chaque minute)
create or replace function public.reassign_tick() returns void
language plpgsql security definer set search_path to 'public' as $$
declare x record; st reassign_settings;
begin
  select * into st from reassign_settings where id = 1;
  -- vendeur sans réponse : candidat suivant
  for x in select rc.id, rc.reassignment_id from reassignment_candidates rc join order_item_reassignments r on r.id = rc.reassignment_id
           where rc.status = 'asked' and rc.expires_at < now() and r.status = 'awaiting_vendor' loop
    update reassignment_candidates set status = 'timeout', answered_at = now() where id = x.id;
    perform reassign_log(x.reassignment_id, 'vendor_timeout', jsonb_build_object('candidate', x.id), 'system');
    update order_item_reassignments set status = 'searching' where id = x.reassignment_id;
    perform reassign_next(x.reassignment_id);
  end loop;
  -- accord du client non obtenu dans le délai : annulation + remboursement
  for x in select t.id, t.reassignment_id from customer_call_tasks t join order_item_reassignments r on r.id = t.reassignment_id
           where t.status = 'open' and t.kind = 'approval' and t.due_at < now() and r.status = 'awaiting_customer' loop
    update customer_call_tasks set status = 'unreachable' where id = x.id;
    perform reassign_fail(x.reassignment_id, 'Accord du client non obtenu dans le délai.');
  end loop;
  -- négociation de prix bloquée plus de 2 délais vendeur : candidat suivant
  for x in select id from order_item_reassignments where status = 'awaiting_price' and updated_at < now() - make_interval(mins => st.vendor_confirm_min * 2) loop
    update reassignment_candidates rc set status = 'refused', answered_at = now() from order_item_reassignments r
      where r.id = x.id and rc.reassignment_id = r.id and rc.product_id = r.new_product_id;
    update order_item_reassignments set status = 'searching' where id = x.id;
    perform reassign_next(x.id);
  end loop;
  -- confirmation de stock : rappel au vendeur
  for x in select i.id, i.product_title, s.owner_id, o.order_number from order_items i join sellers s on s.id = i.seller_id join orders o on o.id = i.order_id
           where i.seller_status = 'pending' and not i.superseded and i.stock_confirmed_at is null and i.stock_reminded_at is null
             and i.created_at < now() - make_interval(mins => st.stock_confirm_min) and i.created_at > now() - interval '2 days' and o.status <> 'Annulée' loop
    update order_items set stock_reminded_at = now() where id = x.id;
    perform notify_seller(x.owner_id, 'order', 'Confirmez votre stock', format('Commande %s : confirmez que vous avez « %s », sinon un autre vendeur pourra être sollicité.', x.order_number, left(x.product_title, 60)), '/dashboard/commandes');
  end loop;
end $$;

do $$ begin
  perform cron.unschedule('reassign-tick') where exists (select 1 from cron.job where jobname = 'reassign-tick');
  perform cron.schedule('reassign-tick', '* * * * *', 'select public.reassign_tick()');
end $$;

-- ---------------------------------------------------------------- Droits d'exécution
do $$
declare f text;
begin
  foreach f in array array['reassign_search(uuid)','reassign_next(uuid)','reassign_fail(uuid,text)','reassign_confirm(uuid)','reassign_after_vendor(uuid)',
    'reassign_start(uuid,text,text,text,text,uuid,uuid)','reassign_tick()','reassign_log(uuid,text,jsonb,text)'] loop
    execute format('revoke all on function public.%s from public, anon, authenticated', f);
  end loop;
  foreach f in array array['courier_report_unavailable(uuid,text,text,text,uuid)','courier_reassign_status(uuid)','courier_price_decision(uuid,boolean)',
    'seller_report_unavailable(uuid,text,uuid)','seller_confirm_stock(uuid)','seller_reassign_inbox()','seller_reassign_answer(uuid,boolean)',
    'seller_lost_seen(uuid)','seller_contest(uuid,text)','seller_lost_sales()','seller_ref_suggestions(text,text)','seller_link_ref(uuid,uuid)',
    'admin_reassign_list(text)','admin_reassign_detail(uuid)','admin_call_result(uuid,text,text)','admin_reassign_action(uuid,text,jsonb)',
    'admin_reassign_settings(jsonb)','admin_refunds(text)','admin_refund_update(uuid,text,text,text,text)','admin_catalog_review()','admin_catalog_link(uuid,uuid)'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
