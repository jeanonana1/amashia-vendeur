-- Calling Center : détail complet d'une commande (bouton « Voir »)
create or replace function public.cc_order_detail(_order uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare x jsonb := public.cc_ctx('cc_order_detail'); o public.orders; d text;
begin
  select * into o from orders where id = _order;
  if o.id is null then raise exception 'Commande introuvable.'; end if;
  d := right(regexp_replace(coalesce(o.contact_phone, ''), '\D', '', 'g'), 9);
  return public.cc_pending_json(o) || jsonb_build_object(
    'payment_phone', o.payment_phone, 'shipping_fee', o.shipping_fee_fcfa, 'discount', coalesce(o.discount_fcfa, 0), 'coupon', o.coupon_code,
    'points_used', coalesce(o.points_used, 0), 'heavy_fee', coalesce(o.heavy_fee_fcfa, 0), 'prime', o.prime_delivery_included, 'guest', o.is_guest,
    'confirmed_at', o.cc_confirmed_at, 'needs_confirm', o.cc_needs_confirm and o.cc_confirmed_at is null,
    'lines', (select coalesce(jsonb_agg(jsonb_build_object('title', i.product_title, 'qty', i.quantity, 'unit', i.unit_price_fcfa, 'total', i.unit_price_fcfa * i.quantity,
        'discount', coalesce(i.discount_fcfa, 0) + coalesce(i.platform_discount_fcfa, 0), 'color', i.color, 'size', i.size, 'image', p.images->>0, 'ref_no', p.ref_no,
        'seller', s.name, 'seller_city', s.city) order by i.id), '[]')
      from order_items i left join products p on p.id = i.product_id left join sellers s on s.id = p.seller_id where i.order_id = o.id),
    'history', (select jsonb_build_object('orders', count(*), 'delivered', count(*) filter (where status = 'Livrée'), 'cancelled', count(*) filter (where status = 'Annulée'))
      from orders where id <> o.id and length(d) = 9 and right(regexp_replace(contact_phone, '\D', '', 'g'), 9) = d),
    'calls', (select coalesce(jsonb_agg(jsonb_build_object('outcome', c.outcome, 'notes', c.notes, 'at', c.created_at, 'by', coalesce(a.full_name, st.full_name)) order by c.created_at desc), '[]')
      from callcenter_calls c left join callcenter_agents a on a.id = c.agent_id left join admin_staff st on st.user_id = c.user_id where c.order_id = o.id)
  );
end $$;
insert into public.admin_fn_sections (fn, sections) values ('cc_order_detail', '{callcenter,callcenter_admin}') on conflict (fn) do update set sections = excluded.sections;
grant execute on function public.cc_order_detail(uuid) to authenticated;
