-- =====================================================================================
-- Livraison en agence : position GPS de l'agence + informations complètes pour le livreur.
-- Migration additive : rien n'est supprimé.
-- =====================================================================================
alter table public.shipping_agencies add column if not exists depot_lat double precision;
alter table public.shipping_agencies add column if not exists depot_lng double precision;
alter table public.shipping_agencies drop constraint if exists shipping_agencies_depot_gps;
alter table public.shipping_agencies add constraint shipping_agencies_depot_gps
  check ((depot_lat is null or depot_lat between -90 and 90) and (depot_lng is null or depot_lng between -180 and 180));

CREATE OR REPLACE FUNCTION public.admin_save_agency(_a jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare rid uuid := nullif(_a->>'id', '')::uuid; regs text[] := coalesce(array(select jsonb_array_elements_text(coalesce(_a->'regions', '[]'))), '{}');
  cts text[] := coalesce(array(select jsonb_array_elements_text(coalesce(_a->'cities', '[]'))), '{}');
  cf jsonb := '{}'::jsonb; e record;
begin
  if nullif(_a->>'id', '') is null then perform public.admin_super_only('ajouter'); end if;  -- création : super administrateur uniquement
  perform public.admin_guard('admin_save_agency');
  if coalesce(btrim(_a->>'name'), '') = '' then raise exception 'Indiquez le nom de l''agence.'; end if;
  if cardinality(regs) = 0 then raise exception 'Choisissez au moins une région desservie.'; end if;
  if coalesce((_a->>'fee')::int, -1) < 0 then raise exception 'Indiquez le tarif général d''expédition.'; end if;
  if coalesce(btrim(_a->>'depot_district'), '') = '' then raise exception 'Indiquez le quartier où se trouve l''agence (ex. Mvan).'; end if;
  -- tarifs par ville : uniquement des villes desservies, montants positifs
  for e in select key, value from jsonb_each_text(coalesce(_a->'city_fees', '{}'::jsonb)) loop
    if nullif(btrim(e.value), '') is null then continue; end if;
    if e.value !~ '^\d+$' then raise exception 'Tarif invalide pour %.', e.key; end if;
    cf := cf || jsonb_build_object(btrim(e.key), e.value::int);
  end loop;
  if rid is null then
    insert into shipping_agencies (name, phone, address, regions, cities, fee, city_fees, depot_city, depot_district, delay_text, notes, is_active)
    values (btrim(_a->>'name'), nullif(btrim(_a->>'phone'), ''), nullif(btrim(_a->>'address'), ''), regs, cts, (_a->>'fee')::int, cf,
      coalesce(nullif(btrim(_a->>'depot_city'), ''), 'Yaoundé'), btrim(_a->>'depot_district'),
      nullif(btrim(_a->>'delay_text'), ''), nullif(btrim(_a->>'notes'), ''), coalesce((_a->>'is_active')::boolean, true)) returning id into rid;
  else
    update shipping_agencies set name = btrim(_a->>'name'), phone = nullif(btrim(_a->>'phone'), ''), address = nullif(btrim(_a->>'address'), ''),
      regions = regs, cities = cts, fee = (_a->>'fee')::int, city_fees = cf,
      depot_city = coalesce(nullif(btrim(_a->>'depot_city'), ''), 'Yaoundé'), depot_district = btrim(_a->>'depot_district'),
      delay_text = nullif(btrim(_a->>'delay_text'), ''), notes = nullif(btrim(_a->>'notes'), ''),
      is_active = coalesce((_a->>'is_active')::boolean, is_active), updated_at = now() where id = rid;
  end if;
  update shipping_agencies set
    depot_lat = case when nullif(_a->>'depot_lat', '') is null then null else (_a->>'depot_lat')::double precision end,
    depot_lng = case when nullif(_a->>'depot_lng', '') is null then null else (_a->>'depot_lng')::double precision end
  where id = rid;
  return rid;
end $function$;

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
    'customer_first_name', coalesce(nullif(split_part(btrim(o.full_name), ' ', 1), ''), 'Client'),
    'customer_name', nullif(btrim(o.full_name), ''),
    'customer_phone', case when _full then nullif(o.contact_phone, '') end,
    'has_customer_phone', coalesce(o.contact_phone, '') <> '',
    'masked_call', _full and d.status in ('assigned', 'picked_up', 'in_transit') and masked_calls_enabled() and coalesce(o.contact_phone, '') <> '',
    'contact_requests', (select coalesce(jsonb_agg(jsonb_build_object('id', q.id, 'reason', q.reason, 'status', q.status, 'admin_note', q.admin_note, 'created_at', q.created_at, 'handled_at', q.handled_at) order by q.created_at desc), '[]'::jsonb)
      from courier_contact_requests q where q.order_id = o.id and q.courier_id = d.courier_id and q.created_at > now() - interval '3 days'),
    'pickup', order_pickup(o.id) - 'seller_id',
    'pickups', (select coalesce(jsonb_agg(distinct jsonb_build_object('name', s.name, 'lat', s.pickup_lat, 'lng', s.pickup_lng, 'address', coalesce(s.pickup_address, nullif((select concat_ws(', ', sp.neighborhood, coalesce(sp.city, s.city)) from seller_profiles sp where sp.id = s.owner_id), ''), s.city), 'district', (select sp.neighborhood from seller_profiles sp where sp.id = s.owner_id))), '[]'::jsonb)
      from order_items i join sellers s on s.id = i.seller_id where i.order_id = o.id and i.seller_status <> 'cancelled'),
    'city', o.city, 'district', o.district,
    'address_details', case when _full then o.address_details end,
    'shipping_mode', o.shipping_mode, 'agency_name', o.shipping_agency_name,
    'agency_depot', (select concat_ws(', ', a.depot_district, a.depot_city) from shipping_agencies a where a.id = o.shipping_agency_id),
    'agency_address', (select a.address from shipping_agencies a where a.id = o.shipping_agency_id),
    'agency_phone', case when _full then (select a.phone from shipping_agencies a where a.id = o.shipping_agency_id) end,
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
    'delivery_status', d.status, 'courier_pay', d.courier_pay, 'cash_collected', d.cash_collected, 'note', d.note,
    'assigned_at', d.assigned_at, 'picked_at', d.picked_at, 'delivered_at', d.delivered_at, 'failed_at', d.failed_at);
$function$;
