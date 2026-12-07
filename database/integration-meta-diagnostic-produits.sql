-- Diagnostic de rentabilité : comportement des visiteurs venus de Facebook, produit par produit (additif)
create or replace function public.seller_fb_products(_since timestamptz) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare sid uuid;
begin
  select id into sid from sellers where owner_id = auth.uid();
  if sid is null then return '[]'::jsonb; end if;
  return coalesce((
    with ev as (
      select product_id, count(distinct visitor_id) filter (where kind = 'product') viewers,
             count(*) filter (where kind = 'cart') carts
      from shop_events where seller_id = sid and created_at >= _since and channel = 'facebook' and product_id is not null
      group by product_id
    ), ord as (
      select oi.product_id, count(distinct oi.order_id) orders,
             sum(oi.unit_price_fcfa * coalesce(oi.quantity, 1) - coalesce(oi.discount_fcfa, 0)) revenue
      from order_items oi join orders o on o.id = oi.order_id
      where oi.seller_id = sid and oi.created_at >= _since and o.traffic_channel = 'facebook'
        and o.status <> 'Annulée' and oi.seller_status <> 'cancelled' and not coalesce(oi.superseded, false)
      group by oi.product_id
    )
    select jsonb_agg(jsonb_build_object(
      'id', p.id, 'title', p.title, 'price', p.price_fcfa, 'original_price', p.original_price_fcfa, 'stock', p.stock,
      'images', jsonb_array_length(coalesce(p.images, '[]'::jsonb)),
      'image', p.images->>0,
      'desc_len', length(regexp_replace(coalesce(p.description, ''), '<[^>]+>', '', 'g')),
      'rating', p.rating, 'reviews', p.reviews_count,
      'viewers', coalesce(e.viewers, 0), 'carts', coalesce(e.carts, 0), 'orders', coalesce(o.orders, 0), 'revenue', coalesce(o.revenue, 0)
    ) order by coalesce(e.viewers, 0) desc)
    from products p
    left join ev e on e.product_id = p.id
    left join ord o on o.product_id = p.id
    where p.seller_id = sid and (e.product_id is not null or o.product_id is not null)
  ), '[]'::jsonb);
end $$;
revoke all on function public.seller_fb_products(timestamptz) from public, anon;
grant execute on function public.seller_fb_products(timestamptz) to authenticated;
