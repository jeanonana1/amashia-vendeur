-- AUDIT DE SÉCURITÉ — corrections base de données (lot 1). Additif : aucune donnée supprimée.
-- S-01 Colonnes « de confiance » des produits et boutiques modifiables par le vendeur lui-même.
-- S-02 Avis publiés en se marquant « validé par l'admin » (contourne le filtre anti-liens).
-- S-03 Signalements de produits modifiables / supprimables par le vendeur visé.
-- S-04 Droits TRUNCATE / écriture inutiles accordés aux rôles publics (défense en profondeur).
-- S-05 Types et tailles de fichiers non limités dans le stockage (pages HTML / SVG piégées).
-- S-06 Fonctions sans chemin de recherche fixé.

-- S-01 ---------------------------------------------------------------------------------------------
-- Les écritures directes depuis le navigateur (rôles anon / authenticated) ne peuvent pas changer
-- note, avis, ventes, badge, Prime (produits) ni note, avis, abonnés, activation (boutiques).
-- Les fonctions de la plateforme (SECURITY DEFINER) et les administrateurs ne sont pas concernés.
create or replace function public.guard_products_trusted() returns trigger language plpgsql security invoker set search_path = public as $$
begin
  if current_user not in ('anon', 'authenticated') or public.has_role(auth.uid(), 'admin'::app_role) then return new; end if;
  if tg_op = 'INSERT' then
    new.rating := 0; new.reviews_count := 0; new.sales := 0; new.badge := null; new.is_prime := false;
  elsif (new.rating, new.reviews_count, new.sales, new.badge, new.is_prime) is distinct from (old.rating, old.reviews_count, old.sales, old.badge, old.is_prime) then
    raise exception 'Note, avis, ventes, badge et Prime d''un produit sont calculés par Amachia.' using errcode = '42501';
  end if;
  return new;
end $$;
drop trigger if exists a_guard_products_trusted on public.products;
create trigger a_guard_products_trusted before insert or update on public.products for each row execute function public.guard_products_trusted();

create or replace function public.guard_sellers_trusted() returns trigger language plpgsql security invoker set search_path = public as $$
begin
  if current_user not in ('anon', 'authenticated') or public.has_role(auth.uid(), 'admin'::app_role) then return new; end if;
  if tg_op = 'INSERT' then
    new.rating := 0; new.reviews_count := 0; new.followers := 0;
  elsif (new.rating, new.reviews_count, new.followers, new.is_active, new.owner_id) is distinct from (old.rating, old.reviews_count, old.followers, old.is_active, old.owner_id) then
    raise exception 'Note, avis, abonnés et activation de la boutique sont gérés par Amachia.' using errcode = '42501';
  end if;
  return new;
end $$;
drop trigger if exists a_guard_sellers_trusted on public.sellers;
create trigger a_guard_sellers_trusted before insert or update on public.sellers for each row execute function public.guard_sellers_trusted();

-- S-02 ---------------------------------------------------------------------------------------------
create or replace function public.guard_reviews_insert() returns trigger language plpgsql security invoker set search_path = public as $$
begin
  if current_user in ('anon', 'authenticated') and not public.has_role(auth.uid(), 'admin'::app_role) then
    new.approved_by_admin := false; new.is_hidden := false; new.hidden_reason := null; new.moderated_at := null;
  end if;
  return new;
end $$;
drop trigger if exists a_guard_reviews_insert on public.reviews;   -- « a_ » : passe avant la modération
create trigger a_guard_reviews_insert before insert on public.reviews for each row execute function public.guard_reviews_insert();

-- S-03 ---------------------------------------------------------------------------------------------
alter table public.product_reports add column if not exists hidden_for_seller boolean not null default false;
create or replace function public.guard_product_reports() returns trigger language plpgsql security invoker set search_path = public as $$
begin
  if current_user not in ('anon', 'authenticated') or public.has_role(auth.uid(), 'admin'::app_role) then return new; end if;
  -- le vendeur peut seulement changer le statut et masquer le signalement de SA liste (l'admin le garde)
  if (to_jsonb(new) - 'status' - 'hidden_for_seller' - 'updated_at') is distinct from (to_jsonb(old) - 'status' - 'hidden_for_seller' - 'updated_at') then
    raise exception 'Seul le statut d''un signalement peut être modifié.' using errcode = '42501';
  end if;
  return new;
end $$;
drop trigger if exists a_guard_product_reports on public.product_reports;
create trigger a_guard_product_reports before update on public.product_reports for each row execute function public.guard_product_reports();
drop policy if exists "Sellers delete reports on own products" on public.product_reports;

-- S-04 ---------------------------------------------------------------------------------------------
do $$ declare t record; begin
  for t in select c.relname from pg_class c where c.relnamespace = 'public'::regnamespace and c.relkind in ('r', 'v', 'm', 'p') loop
    execute format('revoke truncate, references, trigger on public.%I from anon, authenticated', t.relname);
    execute format('revoke insert, update, delete on public.%I from anon', t.relname);
  end loop;
end $$;
grant insert on public.job_applications, public.prime_update_events to anon;
revoke insert, update, delete on public.seller_orders from authenticated;   -- vue en lecture seule

-- S-05 ---------------------------------------------------------------------------------------------
update storage.buckets set allowed_mime_types = array['image/jpeg','image/png','image/webp','image/gif','image/bmp','image/avif','image/heic','image/heif','video/mp4','video/webm','video/quicktime'], file_size_limit = 52428800 where id = 'product-images';
update storage.buckets set allowed_mime_types = array['image/jpeg','image/png','image/webp'], file_size_limit = 10485760 where id = 'catalog-images';
update storage.buckets set allowed_mime_types = array['image/jpeg','image/png','image/webp','image/heic','image/heif'], file_size_limit = 15728640 where id = 'incident-photos';
update storage.buckets set allowed_mime_types = array['image/jpeg','image/png','image/webp','image/heic','image/heif','application/pdf'], file_size_limit = 15728640 where id in ('seller-documents', 'courier-docs');
update storage.buckets set allowed_mime_types = array['image/jpeg','image/png','image/webp','application/pdf'], file_size_limit = 20971520 where id = 'compta-justificatifs';

-- S-06 ---------------------------------------------------------------------------------------------
do $$ declare f record; begin
  for f in select p.oid::regprocedure sig from pg_proc p
           where p.pronamespace = 'public'::regnamespace and p.prokind = 'f'
             and not exists (select 1 from unnest(coalesce(p.proconfig, '{}')) c where c like 'search_path=%')
             and not exists (select 1 from pg_depend d where d.objid = p.oid and d.deptype = 'e') loop
    execute format('alter function %s set search_path = public, extensions', f.sig);
  end loop;
end $$;
