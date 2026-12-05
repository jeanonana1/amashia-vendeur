-- =====================================================================================
-- Supplément de livraison pour les produits lourds / encombrants.
--  * Règle par sous-catégorie (admin) + montant propre à un produit (prioritaire, 0 = aucun supplément).
--  * Montant PAR UNITÉ, ajouté aux frais de livraison (domicile ou agence), y compris pour les abonnés Prime
--    (Prime offre la livraison normale ; le supplément lié au poids reste dû).
--  * Calcul unique côté serveur : panier (delivery_quote_v3) et validation de commande (customer_checkout).
-- Ajouts uniquement : aucune donnée supprimée.
-- =====================================================================================
create table if not exists public.heavy_delivery_rules (
  subcategory_slug text primary key,
  surcharge_fcfa integer not null default 0 check (surcharge_fcfa between 0 and 200000),
  note text,
  is_active boolean not null default true,
  updated_at timestamptz not null default now()
);
alter table public.heavy_delivery_rules enable row level security;
drop policy if exists "heavy rules lecture" on public.heavy_delivery_rules;
create policy "heavy rules lecture" on public.heavy_delivery_rules for select using (true);
alter table public.products add column if not exists delivery_surcharge_fcfa integer check (delivery_surcharge_fcfa is null or delivery_surcharge_fcfa between 0 and 200000);
alter table public.orders add column if not exists heavy_fee_fcfa integer;

-- valeurs de départ (modifiables dans l'admin) : gros électroménager, meubles, matelas, motos, etc.
insert into public.heavy_delivery_rules (subcategory_slug, surcharge_fcfa, note) values
  ('refrigerateurs', 3000, 'Réfrigérateurs et congélateurs : lourds et encombrants'),
  ('machines-a-laver', 3000, 'Machines à laver : 50 à 80 kg'),
  ('cuisinieres', 2500, 'Cuisinières et fours'),
  ('climatiseurs', 2500, 'Climatiseurs : unité intérieure + extérieure'),
  ('fontaines-eau', 1500, 'Fontaines à eau'),
  ('meubles', 3000, 'Meubles : volumineux, souvent à deux personnes'),
  ('literie', 2000, 'Matelas et sommiers'),
  ('tv-home-cinema', 1500, 'Téléviseurs : fragiles et encombrants'),
  ('audio-hi-fi', 1000, 'Chaînes Hi-Fi, grosses enceintes'),
  ('ordinateurs', 1000, 'Ordinateurs de bureau (unité centrale + écran)'),
  ('imprimantes', 1000, 'Imprimantes et scanners'),
  ('onduleurs', 1000, 'Onduleurs et batteries : très lourds'),
  ('moto', 5000, 'Motos et grosses pièces moto'),
  ('pieces-auto', 1000, 'Pièces auto lourdes (batteries, pneus…)'),
  ('velos', 1500, 'Vélos et trottinettes'),
  ('fitness', 2000, 'Appareils de musculation et de fitness'),
  ('agriculture-elevage', 1500, 'Sacs d''aliments, matériel agricole'),
  ('boissons', 500, 'Casiers et packs de boissons')
on conflict (subcategory_slug) do nothing;

-- supplément d'un produit (par unité)
create or replace function public.product_delivery_surcharge(_p uuid) returns integer
language sql stable security definer set search_path to 'public' as $$
  select coalesce(p.delivery_surcharge_fcfa, (select r.surcharge_fcfa from heavy_delivery_rules r where r.subcategory_slug = p.subcategory_slug and r.is_active), 0)
  from products p where p.id = _p
$$;

-- supplément d'un panier : _lines = [{productId, qty}]
create or replace function public.delivery_heavy_fee(_lines jsonb) returns jsonb
language sql stable security definer set search_path to 'public' as $$
  select jsonb_build_object('total', coalesce(sum(x.amount), 0)::int,
    'items', coalesce(jsonb_agg(jsonb_build_object('product_id', x.id, 'title', x.title, 'qty', x.qty, 'unit', x.unit, 'amount', x.amount)) filter (where x.amount > 0), '[]'::jsonb))
  from (
    select p.id, p.title, l.qty, public.product_delivery_surcharge(p.id) unit, public.product_delivery_surcharge(p.id) * l.qty amount
    from (select (e->>'productId')::uuid pid, greatest(coalesce((e->>'qty')::int, 1), 1) qty
          from jsonb_array_elements(coalesce(_lines, '[]'::jsonb)) e where (e->>'productId') ~ '^[0-9a-fA-F-]{36}$') l
    join products p on p.id = l.pid
  ) x
$$;
grant execute on function public.delivery_heavy_fee(jsonb), public.product_delivery_surcharge(uuid) to anon, authenticated;

-- devis du panier : identifiants de produits répétés selon la quantité
create or replace function public.delivery_quote_v3(_city text, _subtotal integer, _district text default null, _agency uuid default null, _products uuid[] default null)
returns jsonb language plpgsql stable security definer set search_path to 'public' as $$
declare q jsonb; h jsonb;
begin
  q := public.prime_apply_quote(auth.uid(), public.delivery_quote_base(_city, _subtotal, _district, _agency), _city, _subtotal, _products);
  h := public.delivery_heavy_fee((select jsonb_agg(jsonb_build_object('productId', x.p, 'qty', x.n)) from (select p, count(*) n from unnest(coalesce(_products, '{}'::uuid[])) p group by p) x));
  return q || jsonb_build_object('fee', coalesce((q->>'fee')::int, 0) + (h->>'total')::int, 'fee_without_heavy', coalesce((q->>'fee')::int, 0),
    'heavy_fee', (h->>'total')::int, 'heavy_items', h->'items');
end $$;

-- admin : règles + produits avec un montant propre
create or replace function public.admin_heavy_delivery(_rules jsonb default null, _product jsonb default null) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare r jsonb;
begin
  perform admin_guard('admin_heavy_delivery');
  if _rules is not null then
    for r in select * from jsonb_array_elements(_rules) loop
      insert into heavy_delivery_rules (subcategory_slug, surcharge_fcfa, note, is_active, updated_at)
      values (r->>'subcategory_slug', greatest(0, least(200000, coalesce((r->>'surcharge_fcfa')::int, 0))), nullif(r->>'note', ''), coalesce((r->>'is_active')::boolean, true), now())
      on conflict (subcategory_slug) do update set surcharge_fcfa = excluded.surcharge_fcfa, note = excluded.note, is_active = excluded.is_active, updated_at = now();
    end loop;
  end if;
  if _product is not null then
    update products set delivery_surcharge_fcfa = case when _product->>'surcharge_fcfa' is null or _product->>'surcharge_fcfa' = '' then null
      else greatest(0, least(200000, (_product->>'surcharge_fcfa')::int)) end
    where id = (_product->>'id')::uuid;
  end if;
  return jsonb_build_object(
    'rules', (select coalesce(jsonb_agg(jsonb_build_object('subcategory_slug', s.slug, 'name', s.name, 'category', c.name,
        'surcharge_fcfa', coalesce(h.surcharge_fcfa, 0), 'note', h.note, 'is_active', coalesce(h.is_active, false),
        'products', (select count(*) from products p where p.subcategory_slug = s.slug and p.is_published)) order by coalesce(h.surcharge_fcfa, 0) desc, c.name, s.name), '[]'::jsonb)
      from subcategories s left join categories c on c.id = s.category_id left join heavy_delivery_rules h on h.subcategory_slug = s.slug),
    'products', (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'title', p.title, 'seller', se.name, 'subcategory', p.subcategory_slug,
        'surcharge_fcfa', p.delivery_surcharge_fcfa, 'rule', (select h.surcharge_fcfa from heavy_delivery_rules h where h.subcategory_slug = p.subcategory_slug and h.is_active)) order by p.title), '[]'::jsonb)
      from products p left join sellers se on se.id = p.seller_id where p.delivery_surcharge_fcfa is not null));
end $$;

create or replace function public.admin_heavy_product_search(_q text) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
begin
  perform admin_guard('admin_heavy_product_search');
  return (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'title', p.title, 'seller', se.name, 'subcategory', p.subcategory_slug,
      'surcharge_fcfa', p.delivery_surcharge_fcfa, 'effective', public.product_delivery_surcharge(p.id))), '[]'::jsonb)
    from (select * from products where is_published and title ilike '%' || btrim(coalesce(_q, '')) || '%' order by title limit 20) p left join sellers se on se.id = p.seller_id);
end $$;

insert into admin_fn_sections (fn, sections) values ('admin_heavy_delivery', array['livraison']), ('admin_heavy_product_search', array['livraison'])
on conflict (fn) do update set sections = excluded.sections;
revoke all on function public.admin_heavy_delivery(jsonb, jsonb), public.admin_heavy_product_search(text) from public, anon;
grant execute on function public.admin_heavy_delivery(jsonb, jsonb), public.admin_heavy_product_search(text) to authenticated;

CREATE OR REPLACE FUNCTION public.customer_checkout(p_request uuid, p_lines jsonb, p_details jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE q2 jsonb; bal integer; use_ integer; uid uuid:=auth.uid(); oid uuid; line jsonb; prod public.products%rowtype; qty integer; sub integer:=0; fee integer; promo text:=upper(btrim(coalesce(p_details->>'promo',''))); ev jsonb; disc integer:=0; elig integer; left_ integer; n integer; i integer:=0; it record; part integer; heavy jsonb; BEGIN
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
 q2:=public.prime_apply_quote(uid,public.delivery_quote_base(p_details->>'city',sub,p_details->>'district',nullif(p_details->>'agencyId','')::uuid),p_details->>'city',sub,(SELECT array_agg((value->>'productId')::uuid) FROM jsonb_array_elements(p_lines)));
 IF q2->>'mode'='agency' AND jsonb_array_length(coalesce(q2->'agencies','[]'::jsonb))>0 AND jsonb_typeof(q2->'agency') IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'Choisissez l''agence d''expédition'; END IF;
 fee:=(q2->>'fee')::int;
 -- supplément « produit lourd » (réfrigérateur, machine à laver, meuble…) : par unité, calculé ici côté serveur
 heavy:=public.delivery_heavy_fee((SELECT jsonb_agg(jsonb_build_object('productId', value->>'productId', 'qty', (value->>'quantity')::int)) FROM jsonb_array_elements(p_lines)));
 fee:=fee+coalesce((heavy->>'total')::int,0);
 UPDATE public.orders SET shipping_mode=q2->>'mode', shipping_agency_id=nullif(q2->'agency'->>'id','')::uuid, shipping_agency_name=q2->'agency'->>'name', agency_fee_fcfa=nullif(q2->>'agency_fee','')::int, dropoff_fee_fcfa=nullif(q2->>'dropoff_fee','')::int WHERE id=oid;
 UPDATE public.orders SET shipping_fee_fcfa=fee,subtotal_fcfa=sub,total_fcfa=sub+fee,heavy_fee_fcfa=nullif((heavy->>'total')::int,0) WHERE id=oid;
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
