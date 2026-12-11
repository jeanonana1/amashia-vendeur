-- Amachia Prime : offre de livraison choisie par le client, appliquée au devis et à la commande (fonctions en ligne + ajouts)
CREATE OR REPLACE FUNCTION public.delivery_quote_base(_city text, _subtotal integer, _district text, _agency uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare s public.platform_settings; z public.delivery_zones; d public.cm_districts; a public.shipping_agencies;
  tt text := nullif(current_setting('amachia.tariff', true), ''); t public.delivery_tariffs; tfee int;
  fee int; reg text := public.cm_region_of(_city); ags jsonb; afee int; dfee int;
begin
  select * into s from platform_settings where id = 1;
  if public.is_local_city(_city) then
    select * into z from delivery_zones where is_active and lower(btrim(city)) = lower(btrim(coalesce(_city, ''))) limit 1;
    select * into d from cm_districts where is_active and lower(city) = lower(btrim(coalesce(_city, ''))) and lower(name) = lower(btrim(coalesce(_district, ''))) limit 1;
    fee := coalesce(d.fee, z.fee, s.shipping_fee, 0);
    -- Amachia Prime : offre d'un livreur / d'une entreprise choisie par le client (prix du réseau, plafond admin appliqué)
    if tt ~ '^[0-9a-fA-F-]{36}$' and d.id is not null then
      select * into t from delivery_tariffs where id = tt::uuid and district_id = d.id;
      if t.id is not null and public.net_tariff_live(t) then tfee := public.net_effective_price(t.price, d.tariff_cap); fee := tfee; end if;
    end if;
    return jsonb_build_object('mode', 'amashia', 'fee', fee,
      'base_fee', fee, 'district_fee', d.fee, 'free_threshold', 0, 'zone', z.city, 'region', reg,
      'delay_label', 'Entre 30 min et 4 h', 'days', 0,
      'tariff', case when tfee is null then null else jsonb_build_object('id', t.id, 'price', tfee) end);
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('id', x.id, 'name', x.name, 'phone', x.phone, 'address', x.address,
      'depot', nullif(concat_ws(', ', x.depot_district, x.depot_city), ''),
      'shipping_fee', public.agency_city_fee(x, _city),
      'dropoff_fee', public.agency_dropoff_fee(coalesce(x.depot_city, 'Yaoundé'), x.depot_district),
      'fee', public.agency_city_fee(x, _city) + public.agency_dropoff_fee(coalesce(x.depot_city, 'Yaoundé'), x.depot_district),
      'delay', x.delay_text, 'notes', x.notes)
      order by x.sort, public.agency_city_fee(x, _city) + public.agency_dropoff_fee(coalesce(x.depot_city, 'Yaoundé'), x.depot_district), x.name), '[]'::jsonb)
    into ags from shipping_agencies x
    where x.is_active and reg is not null and reg = any(x.regions)
      and (cardinality(x.cities) = 0 or lower(btrim(coalesce(_city, ''))) = any(select lower(c) from unnest(x.cities) c));
  if _agency is not null then
    select * into a from shipping_agencies x where x.id = _agency and x.is_active and reg = any(x.regions)
      and (cardinality(x.cities) = 0 or lower(btrim(coalesce(_city, ''))) = any(select lower(c) from unnest(x.cities) c));
    if a.id is not null then
      afee := public.agency_city_fee(a, _city);
      dfee := public.agency_dropoff_fee(coalesce(a.depot_city, 'Yaoundé'), a.depot_district);
    end if;
  end if;
  return jsonb_build_object('mode', 'agency', 'region', reg, 'agencies', ags,
    'agency', case when a.id is null then null else jsonb_build_object('id', a.id, 'name', a.name, 'fee', afee + dfee, 'shipping_fee', afee, 'dropoff_fee', dfee,
      'depot', nullif(concat_ws(', ', a.depot_district, a.depot_city), ''), 'delay', a.delay_text) end,
    'fee', coalesce(afee + dfee, 0), 'base_fee', coalesce(afee + dfee, 0), 'agency_fee', afee, 'dropoff_fee', dfee,
    'free_threshold', 0, 'delay_label', 'Selon l''agence d''expédition choisie', 'days', null);
end $function$;

CREATE OR REPLACE FUNCTION public.customer_checkout(p_request uuid, p_lines jsonb, p_details jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE q2 jsonb; bal integer; use_ integer; uid uuid:=CASE WHEN current_setting('amachia.as_guest', true)='1' THEN NULL ELSE auth.uid() END; oid uuid; line jsonb; prod public.products%rowtype; qty integer; sub integer:=0; fee integer; promo text:=upper(btrim(coalesce(p_details->>'promo',''))); ev jsonb; disc integer:=0; elig integer; left_ integer; n integer; i integer:=0; it record; part integer; heavy jsonb; BEGIN
 IF uid IS NULL AND coalesce(p_details->>'guest','')<>'true' THEN RAISE EXCEPTION 'Connexion requise'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(coalesce(uid::text, 'guest-'||p_request::text),0));
 SELECT id INTO oid FROM public.orders WHERE user_id IS NOT DISTINCT FROM uid AND request_key=p_request; IF oid IS NOT NULL THEN RETURN oid; END IF;
 IF p_request IS NULL OR jsonb_typeof(p_lines)<>'array' OR jsonb_array_length(p_lines)<1 OR jsonb_array_length(p_lines)>100 THEN RAISE EXCEPTION 'Panier invalide'; END IF;
 IF coalesce(p_details->>'city','')='' OR (coalesce(p_details->>'district','')='' AND public.is_local_city(p_details->>'city')) OR coalesce(p_details->>'fullName','')='' OR coalesce(p_details->>'phone','')='' THEN RAISE EXCEPTION 'Adresse et coordonnées requises'; END IF;
 IF coalesce(p_details->>'payment','') NOT IN ('Paiement à la livraison','Orange Money','Mobile Money','Carte bancaire') THEN RAISE EXCEPTION 'Paiement invalide'; END IF;
 -- Coupon vendeur : verrouillé pour respecter le nombre maximum d'utilisations
 IF promo<>'' THEN
  PERFORM 1 FROM public.seller_coupons WHERE upper(code)=promo FOR UPDATE;
  ev:=public.coupon_eval(promo,p_lines,uid);
  IF NOT coalesce((ev->>'ok')::boolean,false) THEN RAISE EXCEPTION 'Code promotionnel : %', ev->>'message'; END IF;
  IF uid IS NULL AND EXISTS (SELECT 1 FROM public.orders WHERE coupon_code=ev->>'code' AND status<>'Annulée'
       AND (contact_phone=p_details->>'phone' OR lower(contact_email)=lower(coalesce(p_details->>'email','-')))) THEN
   RAISE EXCEPTION 'Code promotionnel : Vous avez déjà utilisé ce coupon.';
  END IF;
 END IF;
 -- Deterministic locks avoid concurrent overselling and deadlocks.
 PERFORM id FROM public.products WHERE id IN (SELECT (value->>'productId')::uuid FROM jsonb_array_elements(p_lines)) ORDER BY id FOR UPDATE;
 INSERT INTO public.orders(user_id,request_key,order_number,city,district,address_details,full_name,contact_phone,contact_email,payment_method,payment_phone)
 VALUES(uid,p_request,'AMA-'||upper(substr(replace(p_request::text,'-',''),1,16)),p_details->>'city',p_details->>'district',p_details->>'addressDetails',p_details->>'fullName',p_details->>'phone',p_details->>'email',p_details->>'payment',p_details->>'paymentPhone') RETURNING id INTO oid;
 FOR line IN SELECT value FROM jsonb_array_elements(p_lines) LOOP
 qty:=(line->>'quantity')::integer;
 SELECT * INTO prod FROM public.products WHERE id=(line->>'productId')::uuid;
 IF prod.id IS NULL OR NOT prod.is_published OR qty IS NULL OR qty<1 OR qty>999 OR prod.stock<qty THEN RAISE EXCEPTION 'Produit indisponible ou stock insuffisant'; END IF;
 IF coalesce(line->>'color','')<>'' AND jsonb_array_length(prod.colors)>0 AND NOT prod.colors ? (line->>'color') THEN RAISE EXCEPTION 'Couleur indisponible'; END IF;
 IF coalesce(line->>'size','')<>'' AND jsonb_array_length(prod.sizes)>0 AND NOT prod.sizes ? (line->>'size') THEN RAISE EXCEPTION 'Taille indisponible'; END IF;
 UPDATE public.products SET stock=stock-qty WHERE id=prod.id;
 INSERT INTO public.order_items(order_id,product_id,product_title,unit_price_fcfa,quantity,color,size) VALUES(oid,prod.id,prod.title,prod.price_fcfa,qty,nullif(line->>'color',''),nullif(line->>'size',''));
 sub:=sub+public.product_variant_price(prod.id,nullif(line->>'color',''),nullif(line->>'size',''))*qty;
 END LOOP;
 PERFORM set_config('amachia.tariff', coalesce(substring(coalesce(p_details->>'tariffId','') from '^[0-9a-fA-F-]{36}$'),''), true);  q2:=public.prime_apply_quote(uid,public.delivery_quote_base(p_details->>'city',sub,p_details->>'district',nullif(p_details->>'agencyId','')::uuid),p_details->>'city',sub,(SELECT array_agg((value->>'productId')::uuid) FROM jsonb_array_elements(p_lines)));
 IF q2->>'mode'='agency' AND jsonb_array_length(coalesce(q2->'agencies','[]'::jsonb))>0 AND jsonb_typeof(q2->'agency') IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'Choisissez l''agence d''expédition'; END IF;
 fee:=(q2->>'fee')::int;
 -- supplément « produit lourd » (réfrigérateur, machine à laver, meuble…) : par unité, calculé ici côté serveur
 heavy:=public.delivery_heavy_fee((SELECT jsonb_agg(jsonb_build_object('productId', value->>'productId', 'qty', (value->>'quantity')::int)) FROM jsonb_array_elements(p_lines)));
 fee:=fee+coalesce((heavy->>'total')::int,0);
 UPDATE public.orders SET shipping_mode=q2->>'mode', shipping_agency_id=nullif(q2->'agency'->>'id','')::uuid, shipping_agency_name=q2->'agency'->>'name', agency_fee_fcfa=nullif(q2->>'agency_fee','')::int, dropoff_fee_fcfa=nullif(q2->>'dropoff_fee','')::int WHERE id=oid;
 UPDATE public.orders SET shipping_fee_fcfa=fee,subtotal_fcfa=sub,total_fcfa=sub+fee,heavy_fee_fcfa=nullif((heavy->>'total')::int,0) WHERE id=oid;  -- Amachia Prime : offre de livraison choisie (livreur ou entreprise du réseau)
  UPDATE public.orders SET delivery_tariff_id=nullif(q2->'tariff'->>'id','')::uuid, delivery_tariff_price=nullif(q2->'tariff'->>'price','')::int WHERE id=oid;
 -- Prime : livraison incluse (payée par Amachia), abonnement et raison si non incluse — calculés ici, côté serveur
 UPDATE public.orders SET prime_delivery_included=coalesce((q2->>'prime_included')::boolean,false), prime_subscription_id=nullif(q2->>'prime_subscription_id','')::uuid, prime_delivery_cost_fcfa=CASE WHEN coalesce((q2->>'prime_included')::boolean,false) THEN (q2->>'prime_cost')::int END, shipping_note=q2->>'prime_reason' WHERE id=oid;
 -- Réduction répartie sur les articles concernés (au prorata), pour que chaque vendeur voie son montant net
 IF promo<>'' THEN
  disc:=(ev->>'discount')::int; elig:=(ev->>'eligible_subtotal')::int; left_:=disc;
  SELECT count(*) INTO n FROM public.order_items WHERE order_id=oid AND product_id IN (SELECT jsonb_array_elements_text(ev->'product_ids')::uuid);
  FOR it IN SELECT id, unit_price_fcfa*quantity AS amt FROM public.order_items
            WHERE order_id=oid AND product_id IN (SELECT jsonb_array_elements_text(ev->'product_ids')::uuid) ORDER BY id LOOP
   i:=i+1;
   part:=CASE WHEN i=n THEN left_ ELSE least(left_, round(disc*it.amt/elig::numeric)::int) END;
   left_:=left_-part;
   IF coalesce((ev->>'platform')::boolean,false) THEN UPDATE public.order_items SET platform_discount_fcfa=part WHERE id=it.id; ELSE UPDATE public.order_items SET discount_fcfa=part WHERE id=it.id; END IF;
  END LOOP;
  UPDATE public.orders SET coupon_code=ev->>'code' WHERE id=oid;
 END IF;
 -- Points récompense utilisés (au choix à la place d'un code promo)
 IF uid IS NOT NULL AND promo='' AND coalesce(nullif(p_details->>'points','')::int,0) > 0 THEN
  SELECT coalesce(sum(remaining) filter (where expires_at > now()),0) INTO bal FROM public.reward_lots(uid); -- points non expirés
  -- plafond = commission d'Amachia sur les articles (jamais plus) ; les points ne paient jamais la livraison
    SELECT least((p_details->>'points')::int, bal, greatest(0, subtotal_fcfa-discount_fcfa), public.order_points_cap(oid)) INTO use_ FROM public.orders WHERE id=oid;
  IF use_ > 0 THEN
   UPDATE public.orders SET points_used=use_, total_fcfa=greatest(0, subtotal_fcfa+shipping_fee_fcfa-discount_fcfa-use_) WHERE id=oid;
   INSERT INTO public.reward_transactions(user_id,points,type,description,order_id) VALUES (uid,-use_,'redeem','Points utilisés pour payer la commande',oid);
  END IF;
 END IF;
 -- Les points récompense ne sont plus donnés à la commande : ils sont accordés quand le client
 -- publie un avis sur le produit commandé (voir grant_review_reward).
 IF uid IS NULL THEN UPDATE public.orders SET is_guest=true WHERE id=oid; ELSE DELETE FROM public.cart_items WHERE user_id=uid; END IF;
 RETURN oid; END $function$;

-- Devis côté client avec l'offre choisie (même calcul que la commande)
create or replace function public.delivery_quote_v4(_city text, _subtotal integer, _district text default null, _agency uuid default null, _products uuid[] default null, _tariff uuid default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare std int;
begin
  -- prix standard Amachia (sans offre du réseau), pour comparaison côté client
  perform set_config('amachia.tariff', '', true);
  std := (public.delivery_quote_base(_city, _subtotal, _district, _agency)->>'fee')::int;
  perform set_config('amachia.tariff', coalesce(_tariff::text, ''), true);
  return public.delivery_quote_v3(_city, _subtotal, _district, _agency, _products)
    || jsonb_build_object('offers', public.delivery_offers(_city, _district), 'amachia_fee', std);
end $$;
grant execute on function public.delivery_quote_v4(text, integer, text, uuid, uuid[], uuid) to anon, authenticated;
