-- Réattribution côté livreur : boutiques proposées avec téléphone / adresse / position, et confirmation par le livreur.
CREATE OR REPLACE FUNCTION public.courier_reassign_status(_order uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare c couriers;
begin
  c := current_courier();
  if c.id is null or not exists (select 1 from deliveries d where d.order_id = _order and d.courier_id = c.id) then
    raise exception 'Cette commande ne vous est pas attribuée.' using errcode = '42501';
  end if;
  return (select coalesce(jsonb_agg(jsonb_build_object(
      'id', r.id, 'item_id', r.order_item_id, 'title', it.product_title, 'qty', r.quantity, 'color', it.color, 'size', it.size,
      'reason', r.reason, 'status', r.status, 'match_level', r.match_level, 'client_price', r.client_unit_price, 'note', r.note,
      'created_at', r.created_at, 'updated_at', r.updated_at,
      'candidates', (select coalesce(jsonb_agg(jsonb_build_object('id', rc.id, 'shop', s.name, 'district', sp.neighborhood, 'distance_km', rc.distance_km,
            'price', rc.price, 'status', rc.status, 'level', rc.match_level, 'expires_at', rc.expires_at,
            'phone', nullif(sp.phone, ''), 'address', coalesce(nullif(s.pickup_address, ''), nullif(concat_ws(', ', sp.neighborhood, coalesce(sp.city, s.city)), '')),
            'city', coalesce(sp.city, s.city), 'lat', s.pickup_lat, 'lng', s.pickup_lng, 'product', p.title,
            'image', (select v from jsonb_array_elements_text(coalesce(p.images, '[]'::jsonb)) v where v ~ '^https?://' limit 1)) order by rc.rank), '[]'::jsonb)
          from reassignment_candidates rc join sellers s on s.id = rc.seller_id left join seller_profiles sp on sp.id = s.owner_id
          join products p on p.id = rc.product_id
          where rc.reassignment_id = r.id),
      'current', (select jsonb_build_object('shop', s.name, 'phone', coalesce(nullif(sp.phone, ''), nullif(s2.phone, '')), 'address', coalesce(s.pickup_address, sp.neighborhood, s.city),
            'district', sp.neighborhood, 'city', coalesce(sp.city, s.city), 'lat', s.pickup_lat, 'lng', s.pickup_lng, 'product', p.title, 'price', rc.price,
            'image', (select v from jsonb_array_elements_text(coalesce(p.images, '[]'::jsonb)) v where v ~ '^https?://' limit 1))
          from reassignment_candidates rc join sellers s on s.id = rc.seller_id left join seller_profiles sp on sp.id = s.owner_id
          left join lateral (select null::text phone) s2 on true
          join products p on p.id = rc.product_id
          where rc.reassignment_id = r.id and rc.product_id = r.new_product_id)
    ) order by r.created_at desc), '[]'::jsonb)
    from order_item_reassignments r join order_items it on it.id = r.order_item_id
    where r.order_id = _order and (r.courier_id = c.id or r.courier_id is null) and r.created_at > now() - interval '2 days');
end $function$;

-- Le livreur appelle les boutiques une par une ; dès qu'une boutique confirme au téléphone, il appuie sur
-- « Produit disponible » : les autres boutiques sont écartées et la course est mise à jour avec ce vendeur.
-- Vendeur plus cher que le prix payé par le client : il doit accepter le prix du client (_price_ok = true).
create or replace function public.courier_confirm_candidate(_cand uuid, _price_ok boolean default null) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare c couriers := current_courier(); rc reassignment_candidates; r order_item_reassignments;
begin
  select * into rc from reassignment_candidates where id = _cand for update;
  if rc.id is null then raise exception 'Boutique introuvable.'; end if;
  select * into r from order_item_reassignments where id = rc.reassignment_id for update;
  if c.id is null or r.courier_id is distinct from c.id then raise exception 'Accès refusé.' using errcode = '42501'; end if;
  if r.status not in ('searching', 'awaiting_vendor', 'awaiting_price') then
    return jsonb_build_object('ok', false, 'message', 'Ce signalement est déjà traité.', 'status', r.status);
  end if;
  if rc.status = 'refused' then return jsonb_build_object('ok', false, 'message', 'Cette boutique a déjà refusé.'); end if;
  if rc.price > r.client_unit_price and _price_ok is not true then
    return jsonb_build_object('ok', false, 'need_price', true, 'client_price', r.client_unit_price, 'vendor_price', rc.price,
      'message', 'Ce vendeur est plus cher : il doit accepter le prix payé par le client.');
  end if;
  -- les autres boutiques sont écartées (la demande en cours chez une autre boutique disparaît de son espace)
  update reassignment_candidates set status = 'skipped', answered_at = coalesce(answered_at, now())
   where reassignment_id = r.id and id <> rc.id and status in ('pending', 'asked');
  update reassignment_candidates set status = 'accepted', answered_at = now() where id = rc.id;
  update order_item_reassignments set new_seller_id = rc.seller_id, new_product_id = rc.product_id, match_level = rc.match_level,
    new_unit_price = case when rc.price > r.client_unit_price then r.client_unit_price else new_unit_price end,
    kind = case when rc.price > r.client_unit_price and rc.match_level = 1 then 'price_negotiated' else kind end,
    status = 'awaiting_vendor', updated_at = now()
   where id = r.id;
  perform reassign_log(r.id, 'courier_confirmed', jsonb_build_object('candidate', rc.id, 'seller', rc.seller_id, 'price', rc.price, 'price_ok', _price_ok), 'courier');
  perform reassign_after_vendor(r.id);
  return jsonb_build_object('ok', true, 'status', (select status from order_item_reassignments where id = r.id));
end $$;
revoke all on function public.courier_confirm_candidate(uuid, boolean) from public, anon;
grant execute on function public.courier_confirm_candidate(uuid, boolean) to authenticated;
