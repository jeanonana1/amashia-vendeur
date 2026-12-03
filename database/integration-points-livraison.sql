-- =====================================================================================
-- Points récompense : gagnés uniquement quand la commande est LIVRÉE, annulés si un remboursement est validé.
-- (L'utilisation reste plafonnée à la commission d'Amachia : order_points_cap / points_cap_preview, déjà en place.)
-- Migration additive : aucune donnée supprimée.
-- =====================================================================================

-- 1 % de ce que le client a payé pour les articles (hors livraison, hors réduction et points utilisés), une seule fois par commande
create or replace function public.grant_delivery_points(_order uuid) returns integer
language plpgsql security definer set search_path to 'public' as $$
declare o orders; pts integer;
begin
  select * into o from orders where id = _order;
  if o.id is null or o.user_id is null or o.status <> 'Livrée' then return 0; end if;
  if exists (select 1 from reward_transactions t where t.order_id = o.id and t.type = 'cashback' and t.product_id is null) then return 0; end if;
  pts := floor(greatest(0, coalesce(o.subtotal_fcfa, 0) - coalesce(o.discount_fcfa, 0) - coalesce(o.points_used, 0)) * 0.01)::int;
  if pts <= 0 then return 0; end if;
  insert into reward_transactions (user_id, points, type, description, order_id)
  values (o.user_id, pts, 'cashback', 'Points de la commande ' || o.order_number || ' (livrée)', o.id);
  return pts;
end $$;

create or replace function public.order_delivered_points() returns trigger
language plpgsql security definer set search_path to 'public' as $$
begin
  if new.status = 'Livrée' and old.status is distinct from 'Livrée' then perform public.grant_delivery_points(new.id); end if;
  return null;
end $$;
drop trigger if exists order_delivered_points on public.orders;
create trigger order_delivered_points after update of status on public.orders for each row execute function public.order_delivered_points();

-- les avis ne rapportent plus de points (les points viennent de la livraison) ; le déclencheur est seulement désactivé
alter table public.reviews disable trigger review_reward;

-- remboursement validé : retrait des points gagnés grâce aux articles remboursés (1 % du montant remboursé, jamais plus que ce qui a été gagné)
create or replace function public.refund_revoke_points() returns trigger
language plpgsql security definer set search_path to 'public' as $$
declare o orders; earned integer; revoked integer; pts integer;
begin
  if new.status <> 'refunded' or old.status = 'refunded' then return null; end if;
  select * into o from orders where id = new.order_id;
  if o.id is null or o.user_id is null then return null; end if;
  select coalesce(sum(points), 0) into earned from reward_transactions where order_id = o.id and type = 'cashback';
  select coalesce(-sum(points), 0) into revoked from reward_transactions where order_id = o.id and type = 'refund_reversal';
  pts := least(greatest(earned - revoked, 0), greatest(floor(coalesce(new.amount, 0) * 0.01)::int, 0));
  -- remboursement de toute la commande : tous les points restants de la commande sont retirés
  if coalesce(new.amount, 0) >= greatest(0, coalesce(o.subtotal_fcfa, 0) - coalesce(o.discount_fcfa, 0) - coalesce(o.points_used, 0)) then pts := greatest(earned - revoked, 0); end if;
  if pts > 0 then
    insert into reward_transactions (user_id, points, type, description, order_id)
    values (o.user_id, -pts, 'refund_reversal', 'Points retirés : remboursement validé (commande ' || o.order_number || ')', o.id);
  end if;
  return null;
end $$;
drop trigger if exists refund_revoke_points on public.return_requests;
create trigger refund_revoke_points after update of status on public.return_requests for each row execute function public.refund_revoke_points();

-- commandes d'invité rattachées au compte : points seulement si la commande est déjà livrée
CREATE OR REPLACE FUNCTION public.customer_claim_guest_orders()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'auth'
AS $function$
declare uid uuid := auth.uid(); em text; n int := 0; pts int := 0; r record;
begin
  if uid is null then return jsonb_build_object('orders', 0, 'points', 0); end if;
  select lower(email) into em from auth.users where id = uid and (email_confirmed_at is not null or confirmed_at is not null);
  if em is null or em = '' then return jsonb_build_object('orders', 0, 'points', 0); end if;
  for r in select id, order_number, total_fcfa, status from orders
           where user_id is null and lower(contact_email) = em for update loop
    update orders set user_id = uid, is_guest = false where id = r.id;
    n := n + 1;
    -- points accordés seulement pour une commande déjà livrée (sinon : à la livraison, par order_delivered_points)
    if r.status = 'Livrée' then pts := pts + public.grant_delivery_points(r.id); end if;
  end loop;
  return jsonb_build_object('orders', n, 'points', pts);
end $function$;
