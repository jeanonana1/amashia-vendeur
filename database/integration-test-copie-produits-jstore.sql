-- Données de TEST demandées par le propriétaire : les produits de « J.store » sont copiés dans toutes les autres
-- boutiques, pour tester la recherche du même produit chez un autre vendeur (produit indisponible → réattribution).
-- Même produit = même référence catalogue (ref_id), même prix, même stock, mêmes photos.
-- Rien n'est supprimé. Chaque copie est enregistrée dans « test_product_copies » pour pouvoir la retirer plus tard.
create table if not exists public.test_product_copies (
  product_id uuid primary key references public.products(id),
  source_product_id uuid not null references public.products(id),
  seller_id uuid not null references public.sellers(id),
  created_at timestamptz not null default now()
);
alter table public.test_product_copies enable row level security;
revoke all on public.test_product_copies from anon, authenticated;

do $$
declare src record; tgt record; sp seller_products; newsp uuid; newp uuid; jstore uuid;
begin
  select id into jstore from sellers where name = 'J.store';
  for tgt in select s.id, s.owner_id, s.name from sellers s where s.id <> jstore and s.is_active loop
    for src in select p.* from products p where p.seller_id = jstore and p.is_published loop
      -- déjà copié ? (relance sans doublon)
      if exists (select 1 from test_product_copies c where c.source_product_id = src.id and c.seller_id = tgt.id) then continue; end if;
      select * into sp from seller_products where marketplace_product_id = src.id;
      if tgt.owner_id is not null and sp.id is not null then
        -- même chemin qu'un vrai vendeur : la fiche vendeur publie le produit sur le site client
        insert into seller_products (user_id, name, description, price, compare_at_price, purchase_price, stock, category, status, product_type,
          images, attributes, specifications, variant_images, bundle_items, virtual_files, marketing_angles, ref_id, condition, warranty_months)
        values (tgt.owner_id, sp.name, sp.description, sp.price, sp.compare_at_price, sp.purchase_price, sp.stock, sp.category, sp.status, sp.product_type,
          sp.images, sp.attributes, sp.specifications, sp.variant_images, sp.bundle_items, sp.virtual_files, sp.marketing_angles, coalesce(sp.ref_id, src.ref_id), sp.condition, sp.warranty_months)
        returning id into newsp;
        select marketplace_product_id into newp from seller_products where id = newsp;
        if newp is null then raise exception 'Publication non créée pour % / %', tgt.name, src.title; end if;
        update products set ref_id = src.ref_id, category_slug = src.category_slug, subcategory_slug = src.subcategory_slug, ean = src.ean where id = newp;
      else
        -- boutique sans compte vendeur (Amachia Official) : copie directe du produit
        insert into products (seller_id, category_slug, subcategory_slug, title, description, brand, price_fcfa, original_price_fcfa, stock, images, colors, sizes,
          badge, is_prime, is_published, features, specs, variant_images, attributes, variant_prices, ref_id, condition, warranty_months, ean)
        values (tgt.id, src.category_slug, src.subcategory_slug, src.title, src.description, src.brand, src.price_fcfa, src.original_price_fcfa, src.stock, src.images, src.colors, src.sizes,
          src.badge, src.is_prime, true, src.features, src.specs, src.variant_images, src.attributes, src.variant_prices, src.ref_id, src.condition, src.warranty_months, src.ean)
        returning id into newp;
      end if;
      insert into test_product_copies (product_id, source_product_id, seller_id) values (newp, src.id, tgt.id);
    end loop;
  end loop;
end $$;
