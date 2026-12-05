-- Course avec plusieurs boutiques : pour chaque boutique, articles restant à scanner (« remaining »).
-- L'application envoie le livreur d'abord chez la boutique la plus proche de sa position en temps réel.
CREATE OR REPLACE FUNCTION public.courier_order_json(o orders, d deliveries, _full boolean)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select jsonb_build_object(
    'order_id', o.id, 'order_number', mask_order_number(o.order_number), 'created_at', o.created_at, 'order_status', o.status, 'admin_status', o.admin_status, 'admin_status_at', o.admin_status_at,
    'handover_check', order_needs_handover_check(o), 'validation_method', d.validation_method, 'validated_at', d.validated_at,
    'scan_total', (select coalesce(sum(greatest(i.quantity, 1)), 0) from order_items i where i.order_id = o.id and i.seller_status <> 'cancelled' and coalesce(i.sku, '') <> ''),
    'handover_total', (select count(*) from order_items i where i.order_id = o.id and i.seller_status <> 'cancelled'),
    'handover_done', (select count(*) from delivery_item_handovers h join order_items i on i.id = h.order_item_id where h.order_id = o.id and i.seller_status <> 'cancelled'),
    'scan_done', (select count(*) from order_items i join delivery_item_scans s on s.order_item_id = i.id where i.order_id = o.id and i.seller_status <> 'cancelled'),
    'customer_first_name', case when d.status not in ('assigned') then coalesce(nullif(split_part(btrim(o.full_name), ' ', 1), ''), 'Client') else 'Client' end,
    'customer_name', case when d.status not in ('assigned') then nullif(btrim(o.full_name), '') end,
    'customer_phone', case when _full and d.status not in ('assigned') then nullif(o.contact_phone, '') end,
    'has_customer_phone', d.status not in ('assigned') and coalesce(o.contact_phone, '') <> '',
    'client_locked', d.status = 'assigned',
    'masked_call', _full and d.status in ('picked_up', 'in_transit') and masked_calls_enabled() and coalesce(o.contact_phone, '') <> '',
    'contact_requests', (select coalesce(jsonb_agg(jsonb_build_object('id', q.id, 'reason', q.reason, 'status', q.status, 'admin_note', q.admin_note, 'created_at', q.created_at, 'handled_at', q.handled_at) order by q.created_at desc), '[]'::jsonb)
      from courier_contact_requests q where q.order_id = o.id and q.courier_id = d.courier_id and q.created_at > now() - interval '3 days'),
    'pickup', (order_pickup(o.id) - 'seller_id') || jsonb_build_object('phone', (select nullif(sp.phone, '') from sellers s join seller_profiles sp on sp.id = s.owner_id where s.id = (order_pickup(o.id)->>'seller_id')::uuid)),
    'pickups', (select coalesce(jsonb_agg(x order by x->>'name'), '[]'::jsonb) from (
      select jsonb_build_object('name', s.name, 'phone', nullif(sp.phone, ''), 'lat', s.pickup_lat, 'lng', s.pickup_lng,
        'address', coalesce(s.pickup_address, nullif(concat_ws(', ', sp.neighborhood, coalesce(sp.city, s.city)), ''), s.city),
        'district', sp.neighborhood, 'city', coalesce(sp.city, s.city),
        'units', sum(greatest(i.quantity, 1)),
        'remaining', sum(greatest(greatest(i.quantity, 1) - (select count(*) from delivery_item_scans sc where sc.order_item_id = i.id), 0)) filter (where coalesce(i.sku, '') <> '')) x
      from order_items i join sellers s on s.id = i.seller_id left join seller_profiles sp on sp.id = s.owner_id
      where i.order_id = o.id and i.seller_status <> 'cancelled'
      group by s.id, s.name, sp.phone, s.pickup_lat, s.pickup_lng, s.pickup_address, sp.neighborhood, sp.city, s.city) q),
    'city', o.city, 'district', o.district,
    'address_details', case when _full and d.status not in ('assigned') then o.address_details end,
    'shipping_mode', o.shipping_mode, 'agency_name', o.shipping_agency_name,
    'agency_depot', (select concat_ws(', ', a.depot_district, a.depot_city) from shipping_agencies a where a.id = o.shipping_agency_id),
    'agency_address', (select a.address from shipping_agencies a where a.id = o.shipping_agency_id),
    'agency_phone', case when _full and d.status not in ('assigned') then (select a.phone from shipping_agencies a where a.id = o.shipping_agency_id) end,
    'agency_lat', (select a.depot_lat from shipping_agencies a where a.id = o.shipping_agency_id),
    'agency_lng', (select a.depot_lng from shipping_agencies a where a.id = o.shipping_agency_id),
    'agency_delay', (select a.delay_text from shipping_agencies a where a.id = o.shipping_agency_id),
    'payment_method', o.payment_method,
    'total', o.total_fcfa,
    'to_collect', case when o.payment_method ilike '%livraison%' then o.total_fcfa else 0 end,
    'items', (select coalesce(jsonb_agg(jsonb_build_object('item_id', i.id, 'has_sku', coalesce(i.sku, '') <> '', 'scanned', (select count(*) from delivery_item_scans s where s.order_item_id = i.id) >= greatest(i.quantity, 1), 'scanned_units', (select count(*) from delivery_item_scans s where s.order_item_id = i.id), 'handed', exists (select 1 from delivery_item_handovers h where h.order_item_id = i.id), 'title', i.product_title, 'qty', i.quantity, 'price', i.unit_price_fcfa, 'color', i.color, 'size', i.size,
        'seller', (select s.name from sellers s where s.id = i.seller_id),
        'images', (select coalesce(jsonb_agg(v) filter (where v ~ '^https?://'), '[]'::jsonb) from products p, jsonb_array_elements_text(coalesce(p.images, '[]'::jsonb)) v where p.id = i.product_id)) order by i.created_at), '[]'::jsonb)
      from order_items i where i.order_id = o.id and i.seller_status <> 'cancelled'),
    'delay', case when d.status in ('assigned','picked_up','in_transit') then delivery_delay(d.assigned_at) end, 'delivery_status', d.status, 'courier_pay', d.courier_pay, 'cash_collected', d.cash_collected, 'note', d.note,
    'assigned_at', d.assigned_at, 'picked_at', d.picked_at, 'delivered_at', d.delivered_at, 'failed_at', d.failed_at);
$function$;
