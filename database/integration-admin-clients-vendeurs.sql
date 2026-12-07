-- Admin : liste des comptes avec les informations de boutique pour l'onglet « Vendeurs » (additif)
create or replace function public.admin_customers(_q text default null) returns jsonb
language plpgsql stable security definer set search_path = public as $function$
begin
  perform public.admin_guard('admin_customers');
  return coalesce((
    select jsonb_agg(x order by x->>'created_at' desc) from (
      select jsonb_build_object('id', p.id, 'name', coalesce(p.full_name, u.email), 'email', coalesce(p.email, u.email), 'phone', p.phone,
        'city', p.city, 'district', p.district, 'created_at', coalesce(p.created_at, u.created_at), 'last_sign_in', u.last_sign_in_at,
        'is_seller', s.id is not null,
        'is_admin', public.has_role(p.id, 'admin'),
        'orders', (select count(*) from orders o where o.user_id = p.id and o.status <> 'Annulée'),
        'spent', (select coalesce(sum(o.total_fcfa), 0) from orders o where o.user_id = p.id and o.status <> 'Annulée'),
        'last_order', (select max(o.created_at) from orders o where o.user_id = p.id),
        'reviews', (select count(*) from reviews r where r.user_id = p.id),
        'points', (select coalesce(sum(t.points), 0) from reward_transactions t where t.user_id = p.id),
        'shop_name', s.name, 'shop_slug', s.slug, 'shop_city', s.city, 'shop_active', s.is_active, 'kyc_status', s.kyc_status, 'shop_created_at', s.created_at,
        'products', case when s.id is null then 0 else (select count(*) from products pr where pr.seller_id = s.id and pr.is_published) end,
        'sales_count', case when s.id is null then 0 else (select count(distinct oi.order_id) from order_items oi join orders o on o.id = oi.order_id where oi.seller_id = s.id and o.status <> 'Annulée' and oi.seller_status <> 'cancelled') end,
        'sales_amount', case when s.id is null then 0 else (select coalesce(sum(oi.unit_price_fcfa * coalesce(oi.quantity, 1) - coalesce(oi.discount_fcfa, 0)), 0) from order_items oi join orders o on o.id = oi.order_id where oi.seller_id = s.id and o.status <> 'Annulée' and oi.seller_status <> 'cancelled') end
      ) x
      from profiles p left join auth.users u on u.id = p.id
      left join lateral (select * from sellers s2 where s2.owner_id = p.id order by s2.created_at limit 1) s on true
      where _q is null or _q = '' or coalesce(p.full_name, '') ilike '%' || _q || '%' or coalesce(p.email, u.email, '') ilike '%' || _q || '%' or coalesce(p.phone, '') ilike '%' || _q || '%' or coalesce(s.name, '') ilike '%' || _q || '%'
    ) t
  ), '[]'::jsonb);
end $function$;
