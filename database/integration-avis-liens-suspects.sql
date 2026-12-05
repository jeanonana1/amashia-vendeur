-- =====================================================================================
-- Avis clients vérifiés automatiquement : un avis qui contient un lien (site, lien raccourci, WhatsApp,
-- Telegram, adresse e-mail, lien déguisé « point com »…) est masqué dès son envoi. Il n'apparaît plus sur le
-- site client, dans l'espace vendeur, ni dans les notes et le nombre d'avis. L'auteur le voit toujours dans
-- son compte. L'admin le voit avec le motif et peut le republier s'il s'agit d'une erreur.
-- Avis déjà publiés : vérifiés aussi. Ajouts uniquement : aucun avis supprimé.
-- =====================================================================================
alter table public.reviews add column if not exists is_hidden boolean not null default false;
alter table public.reviews add column if not exists hidden_reason text;
alter table public.reviews add column if not exists moderated_at timestamptz;
alter table public.reviews add column if not exists approved_by_admin boolean not null default false;

create or replace function public.review_link_reason(_t text) returns text
language plpgsql immutable as $$
declare t text := lower(coalesce(_t, ''));
begin
  if t = '' then return null; end if;
  if t ~ 'https?://|www\.' then return 'Lien vers un site'; end if;
  if t ~ '(wa\.me|chat\.whatsapp|whatsapp\.com|t\.me/|telegram\.(me|org)|bit\.ly|tinyurl|goo\.gl|cutt\.ly|rb\.gy|shorturl|is\.gd|ow\.ly|linktr\.ee)' then return 'Lien raccourci ou messagerie'; end if;
  if t ~ '[a-z0-9._%+-]+@[a-z0-9-]+\.[a-z]{2,}' then return 'Adresse e-mail'; end if;
  if t ~ '\m[a-z0-9][a-z0-9-]{1,62}\.(com|net|org|cm|fr|io|me|ly|co|xyz|info|biz|site|online|shop|store|app|link|top|club|live|tk|ml|ga|cf|gq|ru|cn|vip|win|bet|click|tv|pro|us|uk|de)\M' then return 'Adresse de site'; end if;
  if t ~ '(point|dot|\[\.\]|\(\.\))\s*(com|net|org|cm|fr)\M' then return 'Lien déguisé'; end if;
  return null;
end $$;

create or replace function public.trg_review_moderation() returns trigger
language plpgsql security definer set search_path to 'public' as $$
declare why text;
begin
  -- contenu modifié : l'éventuelle validation de l'admin ne vaut plus
  if tg_op = 'UPDATE' and (new.comment is distinct from old.comment or new.title is distinct from old.title or new.author_name is distinct from old.author_name) then
    new.approved_by_admin := false;
  end if;
  if tg_op = 'UPDATE' and new.approved_by_admin and not old.approved_by_admin then
    new.is_hidden := false; new.moderated_at := now(); return new;
  end if;
  if new.approved_by_admin then return new; end if;
  why := coalesce(review_link_reason(new.comment), review_link_reason(new.title), review_link_reason(new.author_name));
  new.is_hidden := why is not null;
  new.hidden_reason := why;
  new.moderated_at := now();
  return new;
end $$;
drop trigger if exists review_moderation on public.reviews;
create trigger review_moderation before insert or update on public.reviews for each row execute function public.trg_review_moderation();

-- note et nombre d'avis : seulement les avis visibles
create or replace function public.recalc_product_rating() returns trigger
language plpgsql security definer set search_path to 'public' as $$
declare pid uuid;
begin
  pid := coalesce(new.product_id, old.product_id);
  update public.products p set
    rating = coalesce((select round(avg(rating)::numeric, 1) from public.reviews where product_id = pid and not is_hidden), 0),
    reviews_count = (select count(*) from public.reviews where product_id = pid and not is_hidden)
  where p.id = pid;
  return null;
end $$;

-- lecture publique : avis masqués invisibles (sauf pour leur auteur et l'équipe Amachia)
drop policy if exists "Anyone can view reviews" on public.reviews;
drop policy if exists "Avis visibles" on public.reviews;
create policy "Avis visibles" on public.reviews for select using (not is_hidden or user_id = auth.uid() or staff_can('avis'));

-- admin : republier un avis masqué par erreur (ou le masquer de nouveau)
create or replace function public.admin_review_visibility(_id uuid, _show boolean) returns void
language plpgsql security definer set search_path to 'public' as $$
begin
  perform admin_guard('admin_review_visibility');
  if _show then update reviews set approved_by_admin = true where id = _id;
  else update reviews set approved_by_admin = false, is_hidden = true, hidden_reason = coalesce(hidden_reason, 'Masqué par Amachia'), moderated_at = now() where id = _id;
  end if;
end $$;
insert into admin_fn_sections (fn, sections) values ('admin_review_visibility', array['avis']) on conflict (fn) do update set sections = excluded.sections;
revoke all on function public.admin_review_visibility(uuid, boolean) from public, anon;
grant execute on function public.admin_review_visibility(uuid, boolean) to authenticated;

CREATE OR REPLACE FUNCTION public.public_seller(_slug text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select jsonb_build_object(
    'id', s.id, 'name', s.name, 'slug', s.slug, 'description', s.description,
    'logo_url', s.logo_url, 'banner_url', s.banner_url, 'city', s.city, 'created_at', s.created_at,
    'products', (select count(*) from products p where p.seller_id = s.id and p.is_published),
    'followers', (select count(*) from seller_followers f where f.seller_id = s.id),
    'reviews', (select count(*) from (select * from reviews where not is_hidden) r join products p on p.id = r.product_id where p.seller_id = s.id),
    'rating', (select round(avg(r.rating)::numeric, 1) from (select * from reviews where not is_hidden) r join products p on p.id = r.product_id where p.seller_id = s.id),
    'sales', (select coalesce(sum(oi.quantity), 0) from order_items oi join orders o on o.id = oi.order_id
              where oi.seller_id = s.id and o.status <> 'Annulée' and oi.seller_status <> 'cancelled')
  )
  from sellers s where s.slug = _slug and s.is_active
$function$;

CREATE OR REPLACE FUNCTION public.seller_dashboard_stats(_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  sid uuid;
  d int := case when _days in (1, 7, 30, 365) then _days else 30 end;
  t_start timestamptz;
  p_start timestamptz;
  bucket text;
  res jsonb;
begin
  select id into sid from sellers where owner_id = auth.uid();
  if sid is null then return null; end if;
  t_start := case when d = 1 then date_trunc('day', now()) else now() - make_interval(days => d) end;
  p_start := t_start - (now() - t_start);
  bucket := case when d = 1 then 'hour' when d = 365 then 'month' else 'day' end;

  with items as (
    select oi.*, o.user_id, o.status as order_status, ((oi.unit_price_fcfa * coalesce(oi.quantity, 1) - coalesce(oi.discount_fcfa, 0))) as amount
    from order_items oi join orders o on o.id = oi.order_id
    where oi.seller_id = sid
  ),
  valid as (select * from items where order_status <> 'Annulée' and seller_status <> 'cancelled'),
  ev as (select * from shop_events where seller_id = sid),
  buckets as (
    select generate_series(date_trunc(bucket, t_start), date_trunc(bucket, now()), ('1 ' || bucket)::interval) as b
  )
  select jsonb_build_object(
    'days', d,
    'balance', public.seller_available_balance(sid),
    'withdrawn', (select coalesce(sum(amount), 0) from seller_withdrawals where seller_id = sid and status in ('pending', 'paid')),
    'pending_balance', (select coalesce(sum(amount - public.item_commission(unit_price_fcfa, quantity, discount_fcfa, commission_pct)), 0) from valid where seller_status in ('pending', 'preparing', 'shipped')), -- net_pending
    'revenue', (select coalesce(sum(amount), 0) from valid where created_at >= t_start),
    'revenue_prev', (select coalesce(sum(amount), 0) from valid where created_at >= p_start and created_at < t_start),
    'orders', (select count(distinct order_id) from valid where created_at >= t_start),
    'orders_prev', (select count(distinct order_id) from valid where created_at >= p_start and created_at < t_start),
    'customers', (select count(distinct user_id) from valid where created_at >= t_start),
    'customers_prev', (select count(distinct user_id) from valid where created_at >= p_start and created_at < t_start),
    'products', (select count(*) from seller_products where user_id = auth.uid()),
    'products_online', (select count(*) from products where seller_id = sid and is_published),
    'visits', (select count(*) from ev where kind in ('shop', 'product') and created_at >= t_start),
    'visits_prev', (select count(*) from ev where kind in ('shop', 'product') and created_at >= p_start and created_at < t_start),
    'visitors', (select count(distinct visitor_id) from ev where created_at >= t_start),
    'visits_today', (select count(*) from ev where kind in ('shop', 'product') and created_at >= date_trunc('day', now())),
    'shop_views', (select count(*) from ev where kind = 'shop' and created_at >= t_start),
    'product_views', (select count(*) from ev where kind = 'product' and created_at >= t_start),
    'cart_adds', (select count(*) from ev where kind = 'cart' and created_at >= t_start),
    'funnel', jsonb_build_object(
      'visitors', (select count(distinct visitor_id) from ev where created_at >= t_start),
      'product_viewers', (select count(distinct visitor_id) from ev where kind = 'product' and created_at >= t_start),
      'cart_adders', (select count(distinct visitor_id) from ev where kind = 'cart' and created_at >= t_start),
      'buyers', (select count(distinct user_id) from valid where created_at >= t_start)
    ),
    'series', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'at', b,
        'views', (select count(*) from ev where kind in ('shop', 'product') and date_trunc(bucket, created_at) = b),
        'carts', (select count(*) from ev where kind = 'cart' and date_trunc(bucket, created_at) = b),
        'orders', (select count(distinct order_id) from valid where date_trunc(bucket, created_at) = b),
        'revenue', (select coalesce(sum(amount), 0) from valid where date_trunc(bucket, created_at) = b)
      ) order by b), '[]'::jsonb) from buckets
    ),
    'top_products', (
      select coalesce(jsonb_agg(t order by (t->>'revenue')::numeric desc), '[]'::jsonb) from (
        select jsonb_build_object('title', min(product_title), 'quantity', sum(quantity), 'revenue', sum(amount)) t
        from valid where created_at >= t_start group by product_id order by sum(amount) desc limit 5
      ) x
    ),
    'followers', (select count(*) from seller_followers where seller_id = sid),
    'rating', (select round(avg(r.rating)::numeric, 1) from (select * from reviews where not is_hidden) r join products p on p.id = r.product_id where p.seller_id = sid),
    'reviews', (select count(*) from (select * from reviews where not is_hidden) r join products p on p.id = r.product_id where p.seller_id = sid),
    'shop', (select jsonb_build_object('id', id, 'slug', slug, 'name', name) from sellers where id = sid)
  ) into res;
  return res;
end $function$;

CREATE OR REPLACE FUNCTION public.seller_reviews()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', r.id, 'rating', r.rating, 'comment', r.comment, 'author', coalesce(nullif(trim(r.author_name), ''), 'Client Amachia'),
    'photos', r.photos, 'verified', r.is_verified_purchase, 'created_at', r.created_at,
    'product_id', p.id, 'product_title', p.title, 'product_image', p.images->>0
  ) order by r.created_at desc), '[]'::jsonb)
  from (select * from reviews where not is_hidden) r join products p on p.id = r.product_id
  where p.seller_id = (select id from sellers where owner_id = auth.uid())
$function$;

CREATE OR REPLACE FUNCTION public.admin_sellers()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  perform public.admin_guard('admin_sellers');
  return coalesce((
    select jsonb_agg(x order by x->>'created_at' desc) from (
      select jsonb_build_object(
        'id', s.id, 'name', s.name, 'slug', s.slug, 'logo_url', s.logo_url, 'city', s.city, 'is_active', s.is_active,
        'created_at', s.created_at, 'followers', s.followers,
        'owner_name', coalesce(nullif(trim(coalesce(sp.first_name, '') || ' ' || coalesce(sp.last_name, '')), ''), pr.full_name),
        'owner_email', u.email, 'owner_phone', sp.phone, 'niu', sp.niu,
        'products', (select count(*) from products p where p.seller_id = s.id and p.is_published),
        'orders', (select count(distinct oi.order_id) from order_items oi where oi.seller_id = s.id and oi.seller_status <> 'cancelled'),
        'revenue', (select coalesce(sum(public.item_net(oi.unit_price_fcfa, oi.quantity, oi.discount_fcfa)), 0) from order_items oi join orders o on o.id = oi.order_id where oi.seller_id = s.id and oi.seller_status <> 'cancelled' and o.status <> 'Annulée'),
        'rating', (select round(avg(r.rating)::numeric, 1) from (select * from reviews where not is_hidden) r join products p on p.id = r.product_id where p.seller_id = s.id),
        'reports', (select count(*) from product_reports pr2 where pr2.seller_id = s.owner_id and pr2.status = 'pending')
      ) x
      from sellers s
      left join auth.users u on u.id = s.owner_id
      left join seller_profiles sp on sp.id = s.owner_id
      left join profiles pr on pr.id = s.owner_id
    ) t
  ), '[]'::jsonb);
end $function$;

CREATE OR REPLACE FUNCTION public.admin_products(_q text DEFAULT NULL::text, _filter text DEFAULT 'all'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  perform public.admin_guard('admin_products');
  return coalesce((
    select jsonb_agg(x order by x->>'created_at' desc) from (
      select jsonb_build_object('id', p.id, 'slug', coalesce(p.slug, p.id::text), 'title', p.title, 'image', p.images ->> 0,
        'price', p.price_fcfa, 'original_price', p.original_price_fcfa, 'stock', p.stock, 'category', p.category_slug,
        'subcategory', p.subcategory_slug, 'is_published', p.is_published, 'created_at', p.created_at,
        'seller', s.name, 'seller_id', s.id,
        'sold', (select coalesce(sum(oi.quantity), 0) from order_items oi where oi.product_id = p.id and oi.seller_status <> 'cancelled'),
        'reviews', (select count(*) from (select * from reviews where not is_hidden) r where r.product_id = p.id),
        'rating', (select round(avg(r.rating)::numeric, 1) from (select * from reviews where not is_hidden) r where r.product_id = p.id),
        'reports', (select count(*) from product_reports pr where pr.listing_id = p.id and pr.status = 'pending')) x
      from products p left join sellers s on s.id = p.seller_id
      where (_q is null or _q = '' or p.title ilike '%' || _q || '%' or coalesce(s.name, '') ilike '%' || _q || '%')
        and (_filter = 'all' or (_filter = 'published' and p.is_published) or (_filter = 'hidden' and not p.is_published)
             or (_filter = 'out_of_stock' and p.stock <= 0))
    ) t
  ), '[]'::jsonb);
end $function$;

CREATE OR REPLACE FUNCTION public.admin_seller_performance(_from timestamp with time zone, _to timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare span interval := _to - _from; p_from timestamptz := _from - (_to - _from);
begin
  perform public.admin_guard('admin_seller_performance');
  if _to <= _from then raise exception 'Période invalide'; end if;
  return coalesce((select jsonb_agg(x order by (x->>'revenue')::numeric desc, x->>'name') from (
    select jsonb_build_object(
      'id', s.id, 'name', s.name, 'slug', s.slug, 'logo', s.logo_url, 'city', s.city, 'created_at', s.created_at,
      'is_active', s.is_active, 'kyc', s.kyc_status, 'followers', coalesce(s.followers, 0),
      'products_total', pc.total, 'products_published', pc.published, 'out_of_stock', pc.out_of_stock, 'low_stock', pc.low_stock,
      'revenue', coalesce(cur.revenue, 0), 'revenue_prev', coalesce(prev.revenue, 0),
      'orders', coalesce(cur.orders, 0), 'orders_prev', coalesce(prev.orders, 0), 'units', coalesce(cur.units, 0),
      'items', coalesce(cur.items, 0), 'cancelled', coalesce(cur.cancelled, 0), 'delivered', coalesce(cur.delivered, 0),
      'avg_ship_hours', cur.avg_ship_hours, 'avg_delivery_hours', cur.avg_delivery_hours,
      'to_ship', coalesce(q.to_ship, 0), 'late', coalesce(q.late, 0),
      'returns', (select count(*) from return_requests r where r.seller_id = s.id and r.created_at >= _from and r.created_at < _to),
      'reports', (select count(*) from product_reports r where r.seller_id = s.owner_id and r.created_at >= _from and r.created_at < _to),
      'reports_pending', (select count(*) from product_reports r where r.seller_id = s.owner_id and r.status = 'pending'),
      'rating', rv.rating, 'reviews', coalesce(rv.n, 0), 'reviews_period', coalesce(rv.n_period, 0),
      'visits', coalesce(tr.visits, 0), 'visitors', coalesce(tr.visitors, 0), 'carts', coalesce(tr.carts, 0),
      'buyers', coalesce(cur.buyers, 0),
      'last_sale', (select max(oi.created_at) from order_items oi where oi.seller_id = s.id and oi.seller_status <> 'cancelled'),
      'paid_out', (select coalesce(sum(amount), 0) from seller_withdrawals w where w.seller_id = s.id and w.status = 'paid'),
      'pending_payout', (select coalesce(sum(amount), 0) from seller_withdrawals w where w.seller_id = s.id and w.status = 'pending')
    ) x
    from sellers s
    left join lateral (
      select count(*) total, count(*) filter (where is_published) published,
             count(*) filter (where is_published and stock <= 0) out_of_stock,
             count(*) filter (where is_published and stock between 1 and 3) low_stock
      from products p where p.seller_id = s.id) pc on true
    left join lateral (
      select sum(public.item_net(oi.unit_price_fcfa, oi.quantity, oi.discount_fcfa)) filter (where oi.seller_status <> 'cancelled' and o.status <> 'Annulée') revenue,
             count(distinct oi.order_id) filter (where oi.seller_status <> 'cancelled' and o.status <> 'Annulée') orders,
             count(distinct o.user_id) filter (where oi.seller_status <> 'cancelled' and o.status <> 'Annulée') buyers,
             sum(oi.quantity) filter (where oi.seller_status <> 'cancelled' and o.status <> 'Annulée') units,
             count(*) items,
             count(*) filter (where oi.seller_status = 'cancelled' or o.status = 'Annulée') cancelled,
             count(*) filter (where oi.seller_status = 'delivered') delivered,
             round(avg(extract(epoch from (oi.shipped_at - oi.created_at)) / 3600) filter (where oi.shipped_at is not null)::numeric, 1) avg_ship_hours,
             round(avg(extract(epoch from (oi.delivered_at - oi.created_at)) / 3600) filter (where oi.delivered_at is not null)::numeric, 1) avg_delivery_hours
      from order_items oi join orders o on o.id = oi.order_id
      where oi.seller_id = s.id and oi.created_at >= _from and oi.created_at < _to) cur on true
    left join lateral (
      select sum(public.item_net(oi.unit_price_fcfa, oi.quantity, oi.discount_fcfa)) revenue, count(distinct oi.order_id) orders
      from order_items oi join orders o on o.id = oi.order_id
      where oi.seller_id = s.id and oi.seller_status <> 'cancelled' and o.status <> 'Annulée'
        and oi.created_at >= p_from and oi.created_at < _from) prev on true
    left join lateral (
      select count(*) filter (where oi.seller_status in ('pending', 'preparing')) to_ship,
             count(*) filter (where oi.seller_status in ('pending', 'preparing') and oi.created_at < now() - interval '48 hours') late
      from order_items oi join orders o on o.id = oi.order_id
      where oi.seller_id = s.id and o.status <> 'Annulée') q on true
    left join lateral (
      select round(avg(r.rating)::numeric, 1) rating, count(*) n,
             count(*) filter (where r.created_at >= _from and r.created_at < _to) n_period
      from (select * from reviews where not is_hidden) r join products p on p.id = r.product_id where p.seller_id = s.id) rv on true
    left join lateral (
      select count(*) filter (where kind in ('shop', 'product')) visits, count(distinct visitor_id) visitors,
             count(*) filter (where kind = 'cart') carts
      from shop_events e where e.seller_id = s.id and e.created_at >= _from and e.created_at < _to) tr on true
  ) t), '[]'::jsonb);
end $function$;

CREATE OR REPLACE FUNCTION public.admin_seller_detail(_seller uuid, _from timestamp with time zone, _to timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare bucket text := case when _to - _from <= interval '2 days' then 'hour' when _to - _from <= interval '92 days' then 'day' else 'month' end;
begin
  perform public.admin_guard('admin_seller_detail');
  return jsonb_build_object(
    'bucket', bucket,
    'series', (select coalesce(jsonb_agg(jsonb_build_object('at', b,
        'revenue', (select coalesce(sum(public.item_net(oi.unit_price_fcfa, oi.quantity, oi.discount_fcfa)), 0)
                    from order_items oi join orders o on o.id = oi.order_id
                    where oi.seller_id = _seller and oi.seller_status <> 'cancelled' and o.status <> 'Annulée'
                      and date_trunc(bucket, oi.created_at at time zone 'Africa/Douala') = b),
        'visits', (select count(*) from shop_events e where e.seller_id = _seller and e.kind in ('shop', 'product')
                      and date_trunc(bucket, e.created_at at time zone 'Africa/Douala') = b)) order by b), '[]'::jsonb)
      from generate_series(date_trunc(bucket, _from at time zone 'Africa/Douala'), date_trunc(bucket, (_to - interval '1 second') at time zone 'Africa/Douala'), ('1 ' || bucket)::interval) b),
    'top_products', (select coalesce(jsonb_agg(t), '[]'::jsonb) from (
        select jsonb_build_object('title', min(oi.product_title), 'image', min(p.images->>0), 'slug', min(p.slug), 'units', sum(oi.quantity),
          'revenue', sum(public.item_net(oi.unit_price_fcfa, oi.quantity, oi.discount_fcfa))) t
        from order_items oi join orders o on o.id = oi.order_id left join products p on p.id = oi.product_id
        where oi.seller_id = _seller and oi.seller_status <> 'cancelled' and o.status <> 'Annulée' and oi.created_at >= _from and oi.created_at < _to
        group by oi.product_id order by sum(public.item_net(oi.unit_price_fcfa, oi.quantity, oi.discount_fcfa)) desc limit 5) x),
    'ratings', (select jsonb_object_agg(k, coalesce(n, 0)) from generate_series(1, 5) k left join (
        select r.rating, count(*) n from (select * from reviews where not is_hidden) r join products p on p.id = r.product_id where p.seller_id = _seller group by 1) c on c.rating = k),
    'channels', (select coalesce(jsonb_agg(jsonb_build_object('channel', ch, 'visits', n) order by n desc), '[]'::jsonb) from (
        select coalesce(nullif(channel, ''), 'direct') ch, count(*) n from shop_events e
        where e.seller_id = _seller and e.kind in ('shop', 'product') and e.created_at >= _from and e.created_at < _to group by 1) c),
    'recent', (select coalesce(jsonb_agg(t), '[]'::jsonb) from (
        select jsonb_build_object('order_number', o.order_number, 'title', oi.product_title, 'qty', oi.quantity, 'status', oi.seller_status,
          'amount', public.item_net(oi.unit_price_fcfa, oi.quantity, oi.discount_fcfa), 'city', o.city, 'created_at', oi.created_at) t
        from order_items oi join orders o on o.id = oi.order_id where oi.seller_id = _seller order by oi.created_at desc limit 8) x)
  );
end $function$;

CREATE OR REPLACE FUNCTION public.seller_new_reviews_count()
 RETURNS integer
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select count(*)::int
  from (select * from public.reviews where not is_hidden) r
  join public.products p on p.id = r.product_id
  join public.sellers s on s.id = p.seller_id
  left join public.seller_profiles sp on sp.id = s.owner_id
  where s.owner_id = auth.uid() and r.created_at > coalesce(sp.reviews_seen_at, '-infinity'::timestamptz);
$function$;

CREATE OR REPLACE FUNCTION public.catalog_cards()
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'public'
AS $function$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', p.id, 'slug', p.slug, 'ref_no', p.ref_no, 'title', p.title,
    'brand', coalesce(nullif(p.brand, ''), p.specs->>'Brand', p.specs->>'Marque'),
    'price_fcfa', p.price_fcfa, 'original_price_fcfa', p.original_price_fcfa, 'stock', p.stock,
    -- 2 photos suffisent pour les listes (la 2e sert au survol)
    'images', case when jsonb_typeof(p.images) = 'array' then (select coalesce(jsonb_agg(e), '[]'::jsonb) from (select e from jsonb_array_elements(p.images) with ordinality t(e, n) where n <= 2) x) else '[]'::jsonb end,
    'sales', p.sales, 'badge', p.badge, 'category_slug', p.category_slug, 'subcategory_slug', p.subcategory_slug,
    'colors', p.colors, 'variant_prices', p.variant_prices,
    -- texte de la description (sans mise en forme), limité : sert uniquement à la recherche
    'search_text', left(regexp_replace(regexp_replace(coalesce(p.description, ''), '<[^>]+>', ' ', 'g'), '\s+', ' ', 'g'), 400),
    'seller_flash_sales', (select coalesce(jsonb_agg(jsonb_build_object('kind', f.kind, 'value', f.value, 'starts_at', f.starts_at, 'ends_at', f.ends_at, 'is_active', f.is_active)), '[]'::jsonb)
                           from seller_flash_sales f where f.product_id = p.id and f.is_active and f.ends_at > now()),
    'sellers', (select jsonb_build_object('id', s.id, 'name', s.name, 'slug', s.slug) from sellers s where s.id = p.seller_id and s.is_active),
    'is_prime', p.is_prime, 'rating_avg', r.avg, 'reviews_n', coalesce(r.n, 0)
  ) order by p.created_at), '[]'::jsonb)
  from products p
  left join lateral (select round(avg(rating)::numeric, 1) avg, count(*) n from reviews where product_id = p.id and not is_hidden) r on true
  where p.is_published;
$function$;

CREATE OR REPLACE FUNCTION public.admin_reviews()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  perform public.admin_guard('admin_reviews');
  return coalesce((
    select jsonb_agg(x order by x->>'created_at' desc) from (
      select jsonb_build_object('id', r.id, 'rating', r.rating, 'title', r.title, 'comment', r.comment, 'author', r.author_name,
        'verified', r.is_verified_purchase, 'hidden', r.is_hidden, 'hidden_reason', r.hidden_reason, 'approved', r.approved_by_admin, 'photos', r.photos, 'created_at', r.created_at,
        'product_title', p.title, 'product_slug', coalesce(p.slug, p.id::text), 'seller', s.name) x
      from reviews r left join products p on p.id = r.product_id left join sellers s on s.id = p.seller_id
    ) t
  ), '[]'::jsonb);
end $function$;

-- vérification des avis déjà publiés (le déclencheur s'applique) puis notes recalculées
update public.reviews set moderated_at = now();
update public.products p set
  rating = coalesce((select round(avg(r.rating)::numeric, 1) from public.reviews r where r.product_id = p.id and not r.is_hidden), 0),
  reviews_count = (select count(*) from public.reviews r where r.product_id = p.id and not r.is_hidden)
where exists (select 1 from public.reviews r where r.product_id = p.id);

-- pas de points récompense pour un avis masqué (lien suspect) ; ils sont accordés s'il est republié par l'admin
create or replace function public.grant_review_reward() returns trigger
language plpgsql security definer set search_path to 'public' as $$
begin
  if new.is_hidden then return null; end if;
  insert into reward_transactions (user_id, points, type, description, order_id, product_id)
  select new.user_id, round((oi.unit_price_fcfa * coalesce(oi.quantity, 1) - coalesce(oi.discount_fcfa, 0)) * 0.01)::int, 'cashback',
         'Points pour votre avis : ' || left(oi.product_title, 60) || ' (commande ' || o.order_number || ')', o.id, new.product_id
  from order_items oi join orders o on o.id = oi.order_id
  where oi.product_id = new.product_id and o.user_id = new.user_id and o.status <> 'Annulée'
    and round((oi.unit_price_fcfa * coalesce(oi.quantity, 1) - coalesce(oi.discount_fcfa, 0)) * 0.01) > 0
  on conflict do nothing;
  return null;
end $$;

drop trigger if exists review_reward_republished on public.reviews;
create trigger review_reward_republished after update of is_hidden on public.reviews
for each row when (old.is_hidden and not new.is_hidden) execute function public.grant_review_reward();
