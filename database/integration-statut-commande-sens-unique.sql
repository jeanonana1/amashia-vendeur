-- Statut des commandes : uniquement vers l'avant (admin)
CREATE OR REPLACE FUNCTION public.admin_set_order_status(_order uuid, _status text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare o public.orders%rowtype; cur int;
  lbl text := case _status when 'pending' then 'Commande reçue' when 'preparing' then 'En préparation'
                           when 'shipped' then 'En cours de livraison' when 'delivered' then 'Livrée' when 'cancelled' then 'Annulée' end;
begin
  perform public.admin_guard('admin_set_order_status');
  if lbl is null then raise exception 'Statut inconnu'; end if;
  select * into o from public.orders where id = _order for update;
  if o.id is null then raise exception 'Commande introuvable'; end if;
  if o.status = 'Annulée' then raise exception 'Cette commande est annulée : son statut ne peut plus changer.'; end if;

  -- le statut avance uniquement : impossible de revenir à une étape précédente (demande du 7 déc. 2026)
  cur := case o.status when 'Livrée' then 3 when 'Expédiée' then 2
           else case when exists (select 1 from public.order_items i where i.order_id = _order and i.seller_status not in ('pending', 'cancelled')) then 1 else 0 end end;
  if _status = 'cancelled' then
    if cur >= 2 then raise exception 'Le colis est déjà en livraison ou livré : la commande ne peut plus être annulée (passez par un retour).'; end if;
  elsif (case _status when 'pending' then 0 when 'preparing' then 1 when 'shipped' then 2 when 'delivered' then 3 end) <= cur then
    raise exception 'Impossible de revenir en arrière : la commande est déjà à cette étape ou plus loin.';
  end if;

  if _status = 'cancelled' then
    -- le statut global d'abord : les déclencheurs « vendeur » ignorent alors la commande annulée
    update public.orders set status = 'Annulée', updated_at = now() where id = _order;
    update public.order_items set seller_status = 'cancelled' where order_id = _order and seller_status <> 'cancelled';
    perform public.add_order_event(_order, 'cancelled', 'Annulée');
    insert into public.reward_transactions (user_id, points, type, description, order_id)
    select o.user_id, o.points_used, 'cancellation', 'Points rendus (commande annulée)', o.id
    where o.points_used > 0 and not exists (select 1 from public.reward_transactions r where r.order_id = o.id and r.type = 'cancellation');
  else
    -- historique de suivi dans l'ordre chronologique (le client le voit tel quel)
    if _status in ('preparing', 'shipped', 'delivered') then perform public.add_order_event(_order, 'preparing', 'En préparation'); end if;
    if _status in ('shipped', 'delivered') then perform public.add_order_event(_order, 'shipped', 'En cours de livraison'); end if;
    if _status = 'delivered' then perform public.add_order_event(_order, 'delivered', 'Livrée'); end if;
    update public.order_items set seller_status = _status where order_id = _order and seller_status <> 'cancelled';
    update public.orders set
      status = case _status when 'delivered' then 'Livrée' when 'shipped' then 'Expédiée' else 'En préparation' end,
      delivered_at = case when _status = 'delivered' then coalesce(delivered_at, now()) else delivered_at end,
      updated_at = now()
    where id = _order;
  end if;
  update public.orders set admin_status = _status, admin_status_at = now() where id = _order;
end $function$;
