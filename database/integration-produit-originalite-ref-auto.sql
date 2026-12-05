-- =====================================================================================
-- Fiches produit : originalité + même produit détecté automatiquement.
--  * seller_check_originality : titre ou description trop proche de la fiche d'un AUTRE vendeur → à personnaliser
--    (évite le plagiat et les fiches identiques).
--  * Même produit du catalogue : si le vendeur ne confirme pas lui-même, le système le détecte en arrière-plan
--    (code-barres EAN, référence / modèle, titre, description, même sous-catégorie) et rattache la fiche au même
--    produit de référence (utile pour la réattribution vers un autre vendeur).
-- Ajouts uniquement : aucune donnée supprimée.
-- =====================================================================================
create or replace function public.strip_html(_t text) returns text language sql immutable as $$
  select btrim(regexp_replace(regexp_replace(coalesce(_t, ''), '<[^>]+>', ' ', 'g'), '\s+', ' ', 'g'))
$$;

-- références / modèles : mots qui mêlent lettres et chiffres (M-WL-OFF65, A15, RTX4060…)
create or replace function public.model_tokens(_t text) returns text[] language sql immutable as $$
  select coalesce(array_agg(distinct m[1]), '{}') from regexp_matches(lower(coalesce(_t, '')), '(?:^|[^a-z0-9-])([a-z0-9-]*[a-z][a-z0-9-]*[0-9][a-z0-9-]*|[0-9][a-z0-9-]*[a-z][a-z0-9-]*)', 'g') m
  where length(m[1]) >= 3
$$;

create or replace function public.seller_check_originality(_title text, _description text default null, _product uuid default null) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare t text := lower(btrim(coalesce(_title, ''))); d text := lower(left(strip_html(_description), 2000)); r1 record; r2 record;
begin
  if length(t) >= 8 then
    select p.title, s.name shop, similarity(lower(p.title), t) sim into r1
      from products p join sellers s on s.id = p.seller_id
     where p.is_published and p.seller_id not in (select my_seller_ids()) and (_product is null or p.id <> _product)
       and lower(p.title) % t
     order by similarity(lower(p.title), t) desc limit 1;
  end if;
  if length(d) >= 120 then
    select p.title, s.name shop, similarity(lower(left(strip_html(p.description), 2000)), d) sim into r2
      from products p join sellers s on s.id = p.seller_id
     where p.is_published and p.seller_id not in (select my_seller_ids()) and (_product is null or p.id <> _product)
       and length(strip_html(p.description)) >= 120
     order by similarity(lower(left(strip_html(p.description), 2000)), d) desc limit 1;
  end if;
  return jsonb_build_object(
    'title_dup', case when r1.sim >= 0.85 then jsonb_build_object('title', r1.title, 'similarity', round(r1.sim::numeric, 2)) end,
    'desc_dup', case when r2.sim >= 0.75 then jsonb_build_object('title', r2.title, 'similarity', round(r2.sim::numeric, 2)) end);
end $$;
revoke all on function public.seller_check_originality(text, text, uuid) from public, anon;
grant execute on function public.seller_check_originality(text, text, uuid) to authenticated;

-- meilleur produit de référence existant pour une nouvelle fiche (sinon null)
create or replace function public.catalog_best_ref(_title text, _brand text, _sub text, _ean text, _desc text, _exclude uuid default null) returns uuid
language plpgsql stable security definer set search_path to 'public' as $$
declare r uuid; mt text[] := model_tokens(_title || ' ' || coalesce(_brand, '')); d text := lower(left(strip_html(_desc), 1500));
begin
  if coalesce(btrim(_ean), '') <> '' then
    select id into r from catalog_refs where ean = btrim(_ean) limit 1;
    if r is not null then return r; end if;
  end if;
  if coalesce(_sub, '') = '' or coalesce(btrim(_title), '') = '' then return null; end if;
  select x.ref_id into r from (
    select p.ref_id,
      greatest(similarity(lower(p.title), lower(_title)), word_similarity(lower(p.title), lower(_title))) ts,
      case when length(d) >= 80 and length(strip_html(p.description)) >= 80 then similarity(lower(left(strip_html(p.description), 1500)), d) else 0 end ds,
      cardinality(array(select unnest(model_tokens(p.title || ' ' || coalesce(p.brand, ''))) intersect select unnest(mt))) > 0 mt_hit,
      (coalesce(p.brand, '') = '' or coalesce(_brand, '') = '' or lower(p.brand) = lower(_brand)) brand_ok
    from products p
    where p.ref_id is not null and p.subcategory_slug = _sub and (_exclude is null or p.id <> _exclude)
  ) x
  where x.brand_ok and (x.ts >= 0.6 or (x.mt_hit and x.ts >= 0.3) or x.ds >= 0.7)
  order by (x.mt_hit)::int desc, greatest(x.ts, x.ds) desc limit 1;
  return r;
end $$;

-- nouveau produit sans référence confirmée : détection automatique avant de créer une nouvelle référence
create or replace function public.trg_product_ref() returns trigger
language plpgsql security definer set search_path to 'public' as $$
declare r uuid;
begin
  if new.ref_id is null then
    r := public.catalog_best_ref(new.title, new.brand, new.subcategory_slug, new.ean, new.description, new.id);
    if r is not null then new.ref_id := r; return new; end if;
    insert into catalog_refs (title, brand, category_slug, subcategory_slug, ean, needs_review)
    values (new.title, new.brand, new.category_slug, new.subcategory_slug, new.ean,
      exists (select 1 from catalog_refs c where c.category_slug = new.category_slug and similarity(lower(c.title), lower(new.title)) > 0.5))
    returning id into r;
    new.ref_id := r;
  end if;
  return new;
end $$;
