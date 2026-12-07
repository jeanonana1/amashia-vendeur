-- Catalogue Facebook / Instagram automatique (additif : aucune donnée supprimée)
create table if not exists public.seller_meta_catalogs (
  owner_id uuid primary key references auth.users(id) on delete cascade,
  feed_token text not null unique default encode(gen_random_bytes(18), 'hex'),
  business_id text, business_name text,
  catalog_id text, catalog_name text,
  feed_id text, pixel_linked boolean not null default false,
  status text not null default 'off' check (status in ('off','active','error')),
  last_upload_at timestamptz, last_error text,
  created_at timestamptz not null default now(), updated_at timestamptz not null default now()
);
alter table public.seller_meta_catalogs enable row level security;
-- aucun accès direct : lecture via la fonction ci-dessous, écriture par le serveur

create or replace function public.seller_meta_catalog() returns jsonb
language plpgsql security definer set search_path = public as $$
declare r public.seller_meta_catalogs; n int;
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  insert into public.seller_meta_catalogs(owner_id) values (auth.uid()) on conflict (owner_id) do nothing;
  select * into r from public.seller_meta_catalogs where owner_id = auth.uid();
  select count(*) into n from public.products p join public.sellers s on s.id = p.seller_id where s.owner_id = auth.uid() and p.is_published and jsonb_array_length(coalesce(p.images,'[]'::jsonb)) > 0;
  return jsonb_build_object(
    'status', r.status, 'business_name', r.business_name, 'catalog_id', r.catalog_id, 'catalog_name', r.catalog_name,
    'pixel_linked', r.pixel_linked, 'last_upload_at', r.last_upload_at, 'last_error', r.last_error,
    'feed_url', 'https://oawobzuyjkcnmaorqfmh.supabase.co/functions/v1/meta-catalog/feed/' || r.feed_token || '.csv',
    'products', n);
end $$;
revoke all on function public.seller_meta_catalog() from public, anon;
grant execute on function public.seller_meta_catalog() to authenticated;

-- images converties en JPEG pour Facebook (le format WebP n'est pas toujours accepté)
insert into storage.buckets (id, name, public) values ('catalog-images', 'catalog-images', true) on conflict (id) do nothing;
