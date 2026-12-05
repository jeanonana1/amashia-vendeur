-- =====================================================================================
-- Étapes de commande différentes pour les commandes EXPÉDIÉES par agence (hors Yaoundé / Douala).
--   Yaoundé / Douala : Commande reçue → En préparation → En cours de livraison → Livrée.
--   Expédition       : Commande reçue → En préparation → Récupérée par le livreur → Déposée à l'agence
--                      → En route vers <ville> → Arrivée à l'agence de <ville> → Retirée par le client.
-- Les 3 dernières étapes sont saisies par l'admin (l'agence n'est pas reliée au système).
-- Le circuit des statuts existant (vendeur payé au dépôt à l'agence, points, commissions) n'est PAS modifié :
-- ces étapes sont une couche de suivi, calculée par une seule fonction utilisée par les 4 sites.
-- Ajouts uniquement : aucune donnée supprimée.
-- =====================================================================================
alter table public.orders add column if not exists ship_ref text;               -- n° du bordereau de l'agence
alter table public.orders add column if not exists ship_shipped_at timestamptz;  -- partie de l'agence de départ
alter table public.orders add column if not exists ship_arrived_at timestamptz;  -- arrivée à l'agence de la ville du client
alter table public.orders add column if not exists ship_collected_at timestamptz; -- retirée par le client

create or replace function public.order_steps(_order uuid) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare o orders; d deliveries; ids text[]; labels text[]; ats timestamptz[]; raw boolean[]; n int; i int; res jsonb := '[]'::jsonb; later boolean := false; cur text; prep timestamptz;
  done boolean[];
begin
  select * into o from orders where id = _order;
  if o.id is null then return null; end if;
  select * into d from deliveries where order_id = o.id order by assigned_at desc nulls last limit 1;
  select min(created_at) into prep from order_events where order_id = o.id and status = 'preparing';
  if o.shipping_mode = 'agency' then
    ids := array['received', 'preparing', 'picked', 'at_agency', 'agency_shipped', 'agency_arrived', 'collected'];
    labels := array['Commande reçue', 'En préparation chez le vendeur', 'Récupérée par le livreur',
      'Déposée à l''agence' || coalesce(' ' || nullif(o.shipping_agency_name, ''), ''),
      'En route vers ' || coalesce(nullif(o.city, ''), 'votre ville'),
      'Arrivée à l''agence de ' || coalesce(nullif(o.city, ''), 'votre ville') || ' : prête à être retirée',
      'Retirée par le client'];
    ats := array[o.created_at, prep, d.picked_at, case when d.status = 'delivered' then d.delivered_at end, o.ship_shipped_at, o.ship_arrived_at, o.ship_collected_at];
    raw := array[true, prep is not null, d.picked_at is not null, d.status = 'delivered', o.ship_shipped_at is not null, o.ship_arrived_at is not null, o.ship_collected_at is not null];
  else
    ids := array['received', 'preparing', 'shipped', 'delivered'];
    labels := array['Commande reçue', 'En préparation', 'En cours de livraison', 'Livrée'];
    ats := array[o.created_at, prep, coalesce(d.picked_at, (select min(created_at) from order_events where order_id = o.id and status = 'shipped')), o.delivered_at];
    raw := array[true, prep is not null or o.status in ('Expédiée', 'Livrée'), o.status in ('Expédiée', 'Livrée'), o.status = 'Livrée'];
  end if;
  n := array_length(ids, 1);
  done := raw;
  -- une étape plus avancée validée valide aussi les précédentes
  for i in reverse n..1 loop
    if coalesce(raw[i], false) then later := true; end if;
    done[i] := later;
  end loop;
  for i in 1..n loop
    if done[i] then cur := labels[i]; end if;
    res := res || jsonb_build_array(jsonb_build_object('id', ids[i], 'label', labels[i], 'done', done[i], 'at', ats[i]));
  end loop;
  return jsonb_build_object('mode', case when o.shipping_mode = 'agency' then 'agency' else 'local' end, 'steps', res,
    'current', case when o.status = 'Annulée' then 'Annulée' else cur end, 'agency', o.shipping_agency_name, 'city', o.city, 'ship_ref', o.ship_ref,
    'finished', o.status = 'Annulée' or done[n]);
end $$;
revoke all on function public.order_steps(uuid) from public, anon;
grant execute on function public.order_steps(uuid) to authenticated;

-- admin : étapes de l'expédition (après le dépôt à l'agence)
create or replace function public.admin_set_ship_stage(_order uuid, _stage text, _ref text default null) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare o orders; lbl text;
begin
  perform admin_guard('admin_set_ship_stage');
  select * into o from orders where id = _order for update;
  if o.id is null then raise exception 'Commande introuvable.'; end if;
  if o.shipping_mode is distinct from 'agency' then raise exception 'Cette commande n''est pas expédiée par agence.'; end if;
  if o.status = 'Annulée' then raise exception 'Commande annulée.'; end if;
  if _stage not in ('agency_shipped', 'agency_arrived', 'collected', 'ref') then raise exception 'Étape inconnue.'; end if;
  update orders set ship_ref = coalesce(nullif(btrim(_ref), ''), ship_ref) where id = o.id;
  if _stage = 'ref' then return order_steps(o.id); end if;
  update orders set
    ship_shipped_at = coalesce(ship_shipped_at, now()),
    ship_arrived_at = case when _stage in ('agency_arrived', 'collected') then coalesce(ship_arrived_at, now()) else ship_arrived_at end,
    ship_collected_at = case when _stage = 'collected' then coalesce(ship_collected_at, now()) else ship_collected_at end,
    updated_at = now()
  where id = o.id;
  lbl := case _stage when 'agency_shipped' then 'En route vers ' || coalesce(o.city, 'votre ville') || coalesce(' (bordereau ' || nullif(btrim(coalesce(_ref, o.ship_ref)), '') || ')', '')
                     when 'agency_arrived' then 'Arrivée à l''agence de ' || coalesce(o.city, 'votre ville') || ' : prête à être retirée'
                     else 'Retirée par le client' end;
  perform add_order_event(o.id, _stage, lbl);
  -- retrait par le client avant tout dépôt enregistré : la commande est close comme livrée
  if _stage = 'collected' and o.status <> 'Livrée' then perform courier_set_order_status(o.id, 'delivered'); end if;
  return order_steps(o.id);
end $$;
insert into admin_fn_sections (fn, sections) values ('admin_set_ship_stage', array['commandes']) on conflict (fn) do update set sections = excluded.sections;
revoke all on function public.admin_set_ship_stage(uuid, text, text) from public, anon;
grant execute on function public.admin_set_ship_stage(uuid, text, text) to authenticated;

-- vendeur : étapes d'une commande qui contient un de ses articles
create or replace function public.seller_order_steps(_order uuid) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
begin
  if not exists (select 1 from order_items i where i.order_id = _order and i.seller_id in (select my_seller_ids())) then
    raise exception 'Accès refusé.' using errcode = '42501';
  end if;
  return order_steps(_order);
end $$;
revoke all on function public.seller_order_steps(uuid) from public, anon;
grant execute on function public.seller_order_steps(uuid) to authenticated;

CREATE OR REPLACE FUNCTION public.admin_order_detail(_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  perform public.admin_guard('admin_order_detail');
  return (
    select jsonb_build_object(
      'order', to_jsonb(o) - 'request_key',
      'courier_lock', public.order_courier_lock(o.id),
      'steps', public.order_steps(o.id),
      'courier', public.order_courier_json(o.id),
      'handover', (select jsonb_build_object('required', public.order_needs_handover_check(o), 'method', dl.validation_method, 'validated_at', dl.validated_at,
          'courier', (select c.full_name from couriers c where c.id = dl.courier_id), 'picked_at', dl.picked_at, 'delivered_at', dl.delivered_at)
        from deliveries dl where dl.order_id = o.id order by dl.assigned_at desc nulls last limit 1),
      'customer', jsonb_build_object('name', coalesce(o.full_name, p.full_name), 'email', coalesce(o.contact_email, p.email), 'phone', coalesce(o.contact_phone, p.phone)),
      'items', (select coalesce(jsonb_agg(jsonb_build_object(
          'id', oi.id, 'title', oi.product_title, 'quantity', oi.quantity, 'unit_price', oi.unit_price_fcfa, 'discount', oi.discount_fcfa,
          'status', oi.seller_status, 'sku', oi.sku, 'scanned_at', (select max(sc.scanned_at) from delivery_item_scans sc where sc.order_item_id = oi.id), 'scanned_units', (select count(*) from delivery_item_scans sc where sc.order_item_id = oi.id), 'handed_at', (select h.handed_at from delivery_item_handovers h where h.order_item_id = oi.id), 'color', oi.color, 'size', oi.size, 'seller', s.name, 'image', pr.images ->> 0,
          'shipped_at', oi.shipped_at, 'delivered_at', oi.delivered_at) order by oi.created_at), '[]'::jsonb)
        from order_items oi left join sellers s on s.id = oi.seller_id left join products pr on pr.id = oi.product_id where oi.order_id = o.id),
      'events', (select coalesce(jsonb_agg(to_jsonb(e) order by e.created_at), '[]'::jsonb) from order_events e where e.order_id = o.id),
      'returns', (select coalesce(jsonb_agg(to_jsonb(r) order by r.created_at), '[]'::jsonb) from return_requests r where r.order_id = o.id)
    )
    from orders o left join profiles p on p.id = o.user_id where o.id = _id
  );
end $function$;

CREATE OR REPLACE FUNCTION public.customer_order_tracking(_number text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select jsonb_build_object(
    'order_number', o.order_number, 'status', o.status, 'created_at', o.created_at, 'delivered_at', o.delivered_at,
    'city', o.city, 'district', o.district, 'total', o.total_fcfa,
    'shipping_mode', o.shipping_mode, 'agency', o.shipping_agency_name, 'ship_ref', o.ship_ref, 'steps', public.order_steps(o.id),
    'items', (select coalesce(jsonb_agg(jsonb_build_object('title', oi.product_title, 'quantity', oi.quantity, 'status', oi.seller_status,
                 'image', (select p.images->>0 from public.products p where p.id = oi.product_id), 'shipped_at', oi.shipped_at, 'delivered_at', oi.delivered_at) order by oi.created_at), '[]'::jsonb)
              from public.order_items oi where oi.order_id = o.id),
    'events', (select coalesce(jsonb_agg(jsonb_build_object('status', e.status, 'label', e.label, 'at', e.created_at) order by e.created_at), '[]'::jsonb)
               from public.order_events e where e.order_id = o.id))
  from public.orders o where o.user_id = auth.uid() and upper(o.order_number) = upper(btrim(_number));
$function$;

-- libellés du suivi pour les commandes expédiées
CREATE OR REPLACE FUNCTION public.courier_set_order_status(_order uuid, _status text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if _status = 'preparing' then
    -- livreur affecté : la commande passe « En préparation » (récupération chez le vendeur)
    update order_items set seller_status = 'preparing' where order_id = _order and seller_status = 'pending';
    perform add_order_event(_order, 'preparing', 'En préparation');
    update orders set updated_at = now() where id = _order and status <> 'Annulée';
    return;
  end if;
  perform add_order_event(_order, 'preparing', 'En préparation');
  -- expédition par agence : libellés du suivi propres à l'expédition
  if exists (select 1 from orders x where x.id = _order and x.shipping_mode = 'agency') then
    perform add_order_event(_order, 'shipped', 'Récupérée par le livreur');
    if _status = 'delivered' then perform add_order_event(_order, 'delivered', (select 'Déposée à l''agence' || coalesce(' ' || nullif(x.shipping_agency_name, ''), '') || ' : expédition vers ' || coalesce(x.city, 'votre ville') || ' en préparation' from orders x where x.id = _order)); end if;
  else
    perform add_order_event(_order, 'shipped', 'En cours de livraison');
    if _status = 'delivered' then perform add_order_event(_order, 'delivered', 'Livrée'); end if;
  end if;
  update order_items set seller_status = _status where order_id = _order and seller_status <> 'cancelled';
  update orders set status = case _status when 'delivered' then 'Livrée' else 'Expédiée' end,
    delivered_at = case when _status = 'delivered' then coalesce(delivered_at, now()) else delivered_at end,
    admin_status = _status, admin_status_at = now(), updated_at = now()
  where id = _order and status <> 'Annulée';
end $function$;
