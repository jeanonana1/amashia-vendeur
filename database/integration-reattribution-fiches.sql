-- Fiche vendeur : produit de référence choisi (« Ce produit ressemble à X »), état et garantie, recopiés sur le produit en ligne.
alter table public.seller_products add column if not exists ref_id uuid references public.catalog_refs(id);
alter table public.seller_products add column if not exists condition text default 'neuf';
alter table public.seller_products add column if not exists warranty_months integer default 0;
CREATE OR REPLACE FUNCTION public.seller_product_publish()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  sid uuid;
  publishable boolean;
  specs_obj jsonb;
  v_groups jsonb;
  v_colors jsonb;
  v_attrs jsonb;
begin
  if pg_trigger_depth() > 1 then return new; end if;

  publishable := new.status = 'active'
    and coalesce(trim(new.name), '') <> ''
    and coalesce(new.price, 0) > 0
    and coalesce(array_length(new.images, 1), 0) > 0;

  if new.marketplace_product_id is null and not publishable then
    return new;
  end if;

  sid := public.ensure_seller_for(new.user_id);

  select coalesce(jsonb_object_agg(s->>'name', coalesce(s->>'value', '')), '{}'::jsonb)
    into specs_obj
  from jsonb_array_elements(case when jsonb_typeof(new.specifications) = 'array' then new.specifications else '[]'::jsonb end) s
  where coalesce(trim(s->>'name'), '') <> '';

  v_groups := public.seller_variant_groups(new.variant_images);
  select coalesce(jsonb_agg(distinct c), '[]'::jsonb) into v_colors
  from (
    select jsonb_array_elements_text(public.seller_attribute_values(new.attributes, array['couleur', 'couleurs', 'color', 'colour', 'colors'])) c
    union
    select g->>'label' from jsonb_array_elements(v_groups) g
  ) x;
  v_attrs := public.seller_other_attributes(new.attributes);

  if new.marketplace_product_id is null then
    insert into public.products (
      seller_id, category_slug, title, description, price_fcfa, original_price_fcfa,
      stock, images, specs, features, colors, sizes, variant_images, attributes, variant_prices, is_published, ref_id, condition, warranty_months
    ) values (
      sid, public.seller_category_slug(new.category), new.name, new.description,
      round(new.price)::int,
      case when new.compare_at_price > new.price then round(new.compare_at_price)::int end,
      greatest(new.stock, 0), to_jsonb(coalesce(new.images, '{}')), specs_obj, '[]'::jsonb,
      v_colors, '[]'::jsonb, v_groups, v_attrs, public.seller_variant_prices(new.attributes), true, new.ref_id, coalesce(new.condition, 'neuf'), coalesce(new.warranty_months, 0)
    )
    returning id into new.marketplace_product_id;
    new.published_at := now();
  else
    update public.products set
      seller_id = sid,
      category_slug = public.seller_category_slug(new.category),
      title = case when coalesce(trim(new.name), '') <> '' then new.name else title end,
      description = new.description,
      price_fcfa = case when coalesce(new.price, 0) > 0 then round(new.price)::int else price_fcfa end,
      original_price_fcfa = case when new.compare_at_price > new.price then round(new.compare_at_price)::int end,
      stock = greatest(new.stock, 0),
      images = case when coalesce(array_length(new.images, 1), 0) > 0 then to_jsonb(new.images) else images end,
      specs = specs_obj,
      colors = v_colors,
      sizes = '[]'::jsonb,
      variant_images = v_groups,
      attributes = v_attrs,
      variant_prices = public.seller_variant_prices(new.attributes),
      is_published = publishable,
      ref_id = coalesce(new.ref_id, ref_id),
      condition = coalesce(new.condition, condition),
      warranty_months = coalesce(new.warranty_months, warranty_months)
    where id = new.marketplace_product_id;
    if publishable and new.published_at is null then new.published_at := now(); end if;
  end if;
  return new;
end $function$
;
