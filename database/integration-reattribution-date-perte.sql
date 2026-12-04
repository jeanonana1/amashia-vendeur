-- Fenêtre « Vous avez perdu une vente » (site vendeur) : vraie date et heure du signalement.
-- Avant : la date venait de confirmed_at, vide quand aucun autre vendeur n'a été trouvé (statut « failed »),
-- ce qui affichait une fausse date. Désormais : at = heure du signalement, + statut et heure de fin du traitement.
CREATE OR REPLACE FUNCTION public.seller_reassign_inbox()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select jsonb_build_object(
    'requests', (select coalesce(jsonb_agg(jsonb_build_object('id', rc.id, 'title', p.title, 'qty', r.quantity,
        'color', regexp_replace(coalesce(it.color, ''), '\s*#[0-9a-fA-F]{3,8}$', ''), 'size', it.size,
        'client_price', r.client_unit_price, 'your_price', rc.price, 'expires_at', rc.expires_at,
        'image', (select v from jsonb_array_elements_text(coalesce(p.images, '[]'::jsonb)) v where v ~ '^https?://' limit 1),
        'order_number', mask_order_number(o.order_number)) order by rc.asked_at), '[]'::jsonb)
      from reassignment_candidates rc join order_item_reassignments r on r.id = rc.reassignment_id
      join products p on p.id = rc.product_id join order_items it on it.id = r.order_item_id join orders o on o.id = r.order_id
      where rc.seller_id in (select my_seller_ids()) and rc.status = 'asked' and rc.expires_at > now()),
    'lost', (select coalesce(jsonb_agg(jsonb_build_object('id', r.id, 'order_number', o.order_number, 'title', it.product_title, 'qty', r.quantity,
        'amount', it.unit_price_fcfa * r.quantity, 'reason', r.reason, 'at', r.created_at, 'status', r.status, 'resolved_at', coalesce(r.confirmed_at, r.failed_at),
        'penalty', (select coalesce(sum(amount), 0) from vendor_penalties vp where vp.reassignment_id = r.id and vp.status = 'active')) order by r.confirmed_at), '[]'::jsonb)
      from order_item_reassignments r join order_items it on it.id = r.order_item_id join orders o on o.id = r.order_id
      where r.origin_seller_id in (select my_seller_ids()) and r.status in ('confirmed', 'failed') and r.origin_seen_at is null and r.reported_by <> 'seller'));
$function$;
