-- Côté client : prix affichés = prix payés (ligne transférée), lignes remplacées jamais listées.

CREATE OR REPLACE FUNCTION public.invoice_json(_order uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare o orders; inv order_invoices; s invoice_settings; p profiles;
begin
  select * into o from orders where id = _order;
  if o.id is null then raise exception 'Commande introuvable.'; end if;
  if o.status <> 'Livrée' then raise exception 'La facture est disponible une fois la commande livrée.'; end if;
  select * into inv from order_invoices where order_id = o.id;
  if inv.order_id is null then
    insert into order_invoices (order_id, number, issued_at)
    values (o.id, 'AMC-' || to_char(coalesce(o.delivered_at, now()) at time zone 'Africa/Douala', 'YYYY') || '-' || lpad(nextval('invoice_number_seq')::text, 6, '0'), coalesce(o.delivered_at, now()))
    on conflict (order_id) do nothing;
    select * into inv from order_invoices where order_id = o.id;
  end if;
  select * into s from invoice_settings where id = 1;
  select * into p from profiles where id = o.user_id;
  return jsonb_build_object(
    'number', inv.number, 'issued_at', inv.issued_at, 'order_number', o.order_number, 'ordered_at', o.created_at,
    'delivered_at', coalesce(o.delivered_at, (select max(d.delivered_at) from deliveries d where d.order_id = o.id and d.status = 'delivered')),
    'customer', jsonb_build_object(
      'name', coalesce(nullif(btrim(o.full_name), ''), p.full_name, 'Client'),
      'district', o.district, 'city', o.city,
      'address', nullif(btrim(regexp_replace(coalesce(o.address_details, ''), '\s*—?\s*GPS:\s*-?[\d.]+,\s*-?[\d.]+', '', 'i')), ''),
      'phone', coalesce(nullif(o.contact_phone, ''), p.phone), 'email', coalesce(nullif(o.contact_email, ''), p.email)),
    'sellers', (select coalesce(jsonb_agg(distinct jsonb_build_object('name', se.name, 'city', se.city, 'slug', se.slug)), '[]'::jsonb)
      from order_items i join sellers se on se.id = i.seller_id where i.order_id = o.id and i.seller_status <> 'cancelled'),
    'items', (select coalesce(jsonb_agg(jsonb_build_object('title', i.product_title, 'sku', i.sku, 'color', regexp_replace(coalesce(i.color, ''), '\s*#[0-9a-fA-F]{3,8}$', ''), 'size', i.size,
        'qty', i.quantity, 'unit', coalesce(i.client_unit_price_fcfa, i.unit_price_fcfa), 'total', coalesce(i.client_unit_price_fcfa, i.unit_price_fcfa) * i.quantity, 'seller', se.name) order by i.created_at, i.id), '[]'::jsonb)
      from order_items i left join sellers se on se.id = i.seller_id where i.order_id = o.id and i.seller_status <> 'cancelled'),
    'subtotal', o.subtotal_fcfa, 'discount', coalesce(o.discount_fcfa, 0), 'coupon', o.coupon_code, 'points', coalesce(o.points_used, 0),
    'shipping', coalesce(o.shipping_fee_fcfa, 0), 'prime_included', coalesce(o.prime_delivery_included, false), 'shipping_mode', o.shipping_mode, 'agency', o.shipping_agency_name,
    'total', o.total_fcfa, 'payment_method', o.payment_method,
    'company', to_jsonb(s) - 'id' - 'updated_at'
  );
end $function$;

CREATE OR REPLACE FUNCTION public.customer_returnable_items()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select coalesce(jsonb_agg(x order by x->>'ordered_at' desc), '[]'::jsonb) from (
    select jsonb_build_object(
      'item_id', oi.id, 'order_number', o.order_number, 'ordered_at', o.created_at, 'title', oi.product_title,
      'quantity', oi.quantity, 'amount', coalesce(oi.client_unit_price_fcfa, oi.unit_price_fcfa) * oi.quantity - oi.discount_fcfa, 'color', oi.color, 'options', oi.size,
      'image', (select p.images->>0 from public.products p where p.id = oi.product_id),
      'delivered_at', oi.delivered_at,
      'deadline', oi.delivered_at + interval '15 days',
      'eligible', (oi.seller_status = 'delivered' and o.status <> 'Annulée' and oi.delivered_at + interval '15 days' >= now()
                   and not exists (select 1 from public.return_requests r where r.order_item_id = oi.id and r.status <> 'refused')),
      'why_not', case
        when exists (select 1 from public.return_requests r where r.order_item_id = oi.id and r.status <> 'refused') then 'Un retour est déjà en cours pour cet article.'
        when o.status = 'Annulée' or oi.seller_status = 'cancelled' then 'Commande annulée.'
        when oi.seller_status <> 'delivered' then 'Le retour est possible une fois l''article livré.'
        when oi.delivered_at + interval '15 days' < now() then 'Le délai de 15 jours après la livraison est dépassé.'
        else null end) x
    from public.order_items oi join public.orders o on o.id = oi.order_id
    where o.user_id = auth.uid()
      -- seuls les articles livrés depuis moins de 15 jours apparaissent (au-delà, retour et remboursement impossibles)
      and oi.seller_status = 'delivered' and o.status <> 'Annulée'
      and oi.delivered_at is not null and oi.delivered_at + interval '15 days' >= now()
  ) t;
$function$;
