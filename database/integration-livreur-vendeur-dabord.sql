-- Livreur : d'abord le vendeur, ensuite le client.
--  * Tant que le colis n'est pas récupéré chez le vendeur (livraison « assigned »), l'application ne reçoit AUCUNE
--    information personnelle du client : ni nom, ni téléphone, ni adresse précise, ni position GPS ; appel au client
--    impossible. Seuls la ville et le quartier de livraison restent visibles (pour organiser la tournée).
--  * Dès la récupération (scan des articles → « picked_up »), tout redevient visible : nom, téléphone, adresse, GPS.
--  * Le téléphone du vendeur (point de ramassage) est fourni dès l'acceptation.
--  * Proposition de course : plus de prénom du client.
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
    'pickups', (select coalesce(jsonb_agg(distinct jsonb_build_object('name', s.name, 'phone', (select nullif(sp.phone, '') from seller_profiles sp where sp.id = s.owner_id), 'lat', s.pickup_lat, 'lng', s.pickup_lng, 'address', coalesce(s.pickup_address, nullif((select concat_ws(', ', sp.neighborhood, coalesce(sp.city, s.city)) from seller_profiles sp where sp.id = s.owner_id), ''), s.city), 'district', (select sp.neighborhood from seller_profiles sp where sp.id = s.owner_id))), '[]'::jsonb)
      from order_items i join sellers s on s.id = i.seller_id where i.order_id = o.id and i.seller_status <> 'cancelled'),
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

CREATE OR REPLACE FUNCTION public.masked_call_prepare(_user uuid, _order uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare c couriers; d deliveries; o orders; s telephony_settings; cid uuid;
begin
  select * into c from couriers where user_id = _user and status = 'active';
  if c.id is null then return jsonb_build_object('error', 'Compte livreur non activé.'); end if;
  select * into d from deliveries where order_id = _order and courier_id = c.id;
  if d.id is null or d.status not in ('picked_up', 'in_transit') then return jsonb_build_object('error', case when d.status = 'assigned' then 'Récupérez d''abord le colis chez le vendeur : le client sera joignable ensuite.' else 'Appel possible uniquement pendant une livraison en cours.' end); end if;
  select * into o from orders where id = _order;
  if coalesce(o.contact_phone, '') = '' then return jsonb_build_object('error', 'Le client n''a pas laissé de numéro.'); end if;
  select * into s from telephony_settings where id = 1;
  if not masked_calls_enabled() then return jsonb_build_object('error', 'Les appels masqués ne sont pas encore activés par Amachia.'); end if;
  if (select count(*) from masked_calls m where m.courier_id = c.id and m.created_at > now() - interval '10 minutes') >= 6 then
    return jsonb_build_object('error', 'Trop d''appels en peu de temps : réessayez dans quelques minutes.');
  end if;
  insert into masked_calls (order_id, courier_id) values (_order, c.id) returning id into cid;
  return jsonb_build_object('call_id', cid, 'courier_phone', '+237' || right(regexp_replace(c.phone, '\D', '', 'g'), 9),
    'customer_phone', '+237' || right(regexp_replace(o.contact_phone, '\D', '', 'g'), 9), 'order_number', o.order_number,
    'account_sid', s.account_sid, 'auth_token', s.auth_token, 'from_number', s.from_number, 'max_minutes', s.max_minutes);
end $function$;

CREATE OR REPLACE FUNCTION public.courier_requests()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare c couriers := current_courier();
begin
  if c.id is null then raise exception 'Compte livreur non activé.'; end if;
  return coalesce((select jsonb_agg(x.j order by (x.j->>'pickup_km')::double precision nulls last, x.j->>'created_at' desc) from (
    select jsonb_build_object(
      'order_id', o.id, 'order_number', o.order_number, 'created_at', o.created_at,
      'customer_first_name', 'Client',
      'city', o.city, 'district', case when o.shipping_mode = 'agency' then null else o.district end,
      'shipping_mode', o.shipping_mode, 'agency_name', o.shipping_agency_name,
      'agency_depot', (select concat_ws(', ', a.depot_district, a.depot_city) from shipping_agencies a where a.id = o.shipping_agency_id),
      'payment_method', o.payment_method, 'total', o.total_fcfa,
      'to_collect', case when o.payment_method ilike '%livraison%' then o.total_fcfa else 0 end,
      'items_count', (select coalesce(sum(i.quantity), 0) from order_items i where i.order_id = o.id and i.seller_status <> 'cancelled'),
      'courier_pay', c.pay_per_delivery,
      'pickup', order_pickup(o.id) - 'seller_id',
      'pickup_km', e->'km', 'wave', e->'wave', 'exclusive_until', e->'exclusive_until') j
    from orders o cross join lateral (select dispatch_eligible(o, c) e) el
    where o.status not in ('Annulée', 'Livrée') and o.created_at > now() - interval '3 days' and coalesce(o.total_fcfa, 0) > 0
      and not exists (select 1 from deliveries d where d.order_id = o.id and d.status in ('assigned', 'picked_up', 'in_transit', 'delivered'))
      and el.e is not null
  ) x), '[]'::jsonb);
end $function$;
