-- =====================================================================
-- Amachia — Sécurité, étape F : livraisons de la marketplace amachia.com
-- Mêmes garanties que Prime pour la remise : validation uniquement depuis le
-- téléphone enregistré du livreur assigné, alerte si un autre livreur tente de
-- valider, preuve non modifiable (registre des remises) à la prise en charge et
-- à la livraison. Migration ADDITIVE.
-- =====================================================================
alter table public.handover_events add column if not exists source text not null default 'prime';

create or replace function public.market_handover_log(_order uuid, _c couriers, _type text, _detail jsonb default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  insert into handover_events (request_id, courier_id, courier_name, actor_user, type, method, lat, lng, device_id, detail, source)
  values (_order, _c.id, _c.full_name, auth.uid(), _type, null, _c.last_lat, _c.last_lng,
    (select s.device_id from courier_session_devices s where s.session_id = coalesce(auth.jwt() ->> 'session_id', '') limit 1), _detail, 'marketplace');
end $$;
revoke all on function public.market_handover_log(uuid, couriers, text, jsonb) from public, anon, authenticated;

-- tentative sur une commande attribuée à un autre livreur : alerte (le refus reste)
create or replace function public.market_wrong_courier(_order uuid, _c couriers, _what text) returns jsonb language plpgsql security definer set search_path = public as $$
declare d deliveries;
begin
  select * into d from deliveries where order_id = _order;
  if d.id is not null and d.courier_id is distinct from _c.id then
    insert into security_alerts (courier_id, kind, detail) values (_c.id, 'mauvais_livreur',
      jsonb_build_object('courier', _c.full_name, 'courier_code', _c.courier_code, 'etape', _what, 'source', 'marketplace',
        'order_number', (select order_number from orders where id = _order), 'assigned_courier', d.courier_id));
    perform public.market_handover_log(_order, _c, 'wrong_driver', jsonb_build_object('etape', _what));
  end if;
  return jsonb_build_object('ok', false, 'error', 'Cette livraison ne vous est pas attribuée.' || case when d.id is not null and d.courier_id is distinct from _c.id then ' Amachia est prévenu.' else '' end);
end $$;
revoke all on function public.market_wrong_courier(uuid, couriers, text) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.courier_validate_handover(_order uuid, _value text, _method text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare c couriers := current_courier(); d deliveries; o orders; v text := norm_code(_value); it order_items;
  n_total int; n_done int; how text;
begin
  if c.id is null then raise exception 'Compte livreur non activé.'; end if;
  select * into d from deliveries where order_id = _order and courier_id = c.id;
  if d.id is null then return public.market_wrong_courier(_order, c, 'livraison'); end if;
  if not public.courier_device_ok(c) then
    return jsonb_build_object('ok', false, 'error', 'Validation possible uniquement depuis votre téléphone enregistré dans l''application Prime.');
  end if;
  if d.status = 'delivered' then return jsonb_build_object('ok', false, 'delivered', true, 'error', 'Ce colis a déjà été livré.'); end if;
  if d.status not in ('picked_up', 'in_transit') then raise exception 'Récupérez d''abord le colis chez le vendeur.'; end if;
  if _method not in ('qr', 'order_number') then raise exception 'Méthode de validation inconnue.'; end if;
  if v = '' then return jsonb_build_object('ok', false, 'error', 'Code illisible : scannez à nouveau.'); end if;
  select * into o from orders where id = _order;
  select count(*) into n_total from order_items i where i.order_id = _order and i.seller_status <> 'cancelled';

  -- 1) QR code (ou code à 6 caractères) d'un produit de la commande
  select i.* into it from order_items i where i.order_id = _order and i.seller_status <> 'cancelled'
    and (norm_code('AMASHIA' || o.order_number || i.handover_code) = v or norm_code(i.handover_code) = v) limit 1;
  if it.id is not null then
    how := case when _method = 'qr' then 'qr' else 'code' end;
  -- 2) QR de commande ou numéro de commande : accepté seulement pour une commande d'un seul produit
  elsif v = norm_code('AMASHIA' || o.order_number || o.delivery_code) or v = norm_code(o.order_number || o.delivery_code) or v = norm_code(o.order_number) then
    if n_total > 1 then
      return jsonb_build_object('ok', false, 'error', 'Cette commande contient ' || n_total || ' produits : scannez le QR code de chaque produit affiché par le client.');
    end if;
    select i.* into it from order_items i where i.order_id = _order and i.seller_status <> 'cancelled' limit 1;
    how := case when v = norm_code(o.order_number) then 'order_number' else 'qr' end;
  else
    if courier_code_delivered(v) then
      return jsonb_build_object('ok', false, 'delivered', true, 'error', 'Ce colis a déjà été livré. Ce QR code ne peut plus être utilisé.');
    end if;
    return jsonb_build_object('ok', false, 'error', case when _method = 'qr' then 'Ce QR code ne correspond à aucun produit de cette commande.' else 'Ce code ne correspond pas à cette commande.' end);
  end if;

  if exists (select 1 from delivery_item_handovers h where h.order_item_id = it.id) then
    return jsonb_build_object('ok', false, 'error', 'Ce produit a déjà été remis (' || it.product_title || '). Scannez le QR code du produit suivant.');
  end if;
  insert into delivery_item_handovers (order_item_id, order_id, courier_id, method) values (it.id, _order, c.id, how);
  select count(*) into n_done from delivery_item_handovers h join order_items i on i.id = h.order_item_id
    where h.order_id = _order and i.seller_status <> 'cancelled';
  if n_done >= n_total then
    update deliveries set validation_method = case when exists (select 1 from delivery_item_handovers h where h.order_id = _order and h.method = 'qr') then 'qr' else 'order_number' end,
      validated_at = now(), updated_at = now() where id = d.id;
    perform public.market_handover_log(_order, c, 'delivery_ok', jsonb_build_object('products', n_total));
    perform add_order_event(_order, 'handover_checked', 'Remise vérifiée : ' || n_total || ' produit' || case when n_total > 1 then 's' else '' end || ' scanné' || case when n_total > 1 then 's' else '' end || ' chez le client');
  end if;
  return jsonb_build_object('ok', true, 'method', how, 'title', it.product_title, 'done', n_done, 'total', n_total, 'complete', n_done >= n_total);
end $function$

;
CREATE OR REPLACE FUNCTION public.courier_scan_item(_order uuid, _code text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare c couriers := current_courier(); d deliveries; it order_items; code text := norm_code(_code); n_total int; n_done int; n_item int;
begin
  if c.id is null then raise exception 'Compte livreur non activé.'; end if;
  select * into d from deliveries where order_id = _order and courier_id = c.id;
  if d.id is null then return public.market_wrong_courier(_order, c, 'prise_en_charge'); end if;
  if not public.courier_device_ok(c) then
    return jsonb_build_object('ok', false, 'error', 'Validation possible uniquement depuis votre téléphone enregistré dans l''application Prime.');
  end if;
  if d.status <> 'assigned' then raise exception 'Les produits de cette commande ont déjà été récupérés.'; end if;
  if code = '' then return jsonb_build_object('ok', false, 'error', 'Code illisible : scannez à nouveau.'); end if;
  -- produit de la commande avec ce code-barres
  select i.* into it from order_items i where i.order_id = _order and i.seller_status <> 'cancelled' and norm_code(i.sku) = code
    order by ((select count(*) from delivery_item_scans s where s.order_item_id = i.id) >= greatest(i.quantity, 1)), i.created_at limit 1;
  if it.id is null then
    return jsonb_build_object('ok', false, 'error', 'Ce n''est pas le bon produit : il ne fait pas partie de cette commande. Scannez un autre produit.');
  end if;
  select count(*) into n_item from delivery_item_scans where order_item_id = it.id;
  if n_item >= greatest(it.quantity, 1) then
    return jsonb_build_object('ok', false, 'error', 'Ce produit a déjà été scanné (' || n_item || '/' || greatest(it.quantity, 1) || '). Scannez le produit suivant de la commande.');
  end if;
  -- un exemplaire de plus (1/3, 2/3, 3/3)
  insert into delivery_item_scans (order_item_id, unit, order_id, courier_id, scanned_code) values (it.id, n_item + 1, _order, c.id, code)
    on conflict do nothing;
  select coalesce(sum(greatest(i.quantity, 1)), 0) into n_total from order_items i
    where i.order_id = _order and i.seller_status <> 'cancelled' and coalesce(i.sku, '') <> '';
  select count(*) into n_done from delivery_item_scans s join order_items i on i.id = s.order_item_id
    where i.order_id = _order and i.seller_status <> 'cancelled';
  perform public.market_handover_log(_order, c, 'pickup_scan', jsonb_build_object('item', it.product_title, 'unit', n_item + 1));
  return jsonb_build_object('ok', true, 'title', it.product_title, 'qty', it.quantity, 'unit', n_item + 1,
    'scanned', n_done, 'total', n_total, 'complete', n_done >= n_total);
end $function$

;
