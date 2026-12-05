-- =====================================================================================
-- Connexion des comptes publicitaires Facebook / TikTok par connexion officielle (OAuth) :
-- le vendeur se connecte, puis choisit son compte publicitaire et son pixel dans une liste.
-- Les jetons d'accès restent côté serveur (jamais envoyés au navigateur). Ajouts uniquement.
-- =====================================================================================
create table if not exists public.seller_ad_connections (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null,
  provider text not null check (provider in ('facebook', 'tiktok')),
  status text not null default 'pending' check (status in ('pending', 'authorized', 'connected', 'disconnected', 'error')),
  state text unique,
  access_token text,
  token_expires_at timestamptz,
  accounts jsonb not null default '[]'::jsonb,   -- comptes publicitaires (+ pixels) proposés au vendeur
  ad_account_id text,
  ad_account_name text,
  pixel_id text,
  pixel_name text,
  error text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists seller_ad_connections_owner on public.seller_ad_connections(owner_id, provider, created_at desc);
alter table public.seller_ad_connections enable row level security;
revoke all on public.seller_ad_connections from anon, authenticated;

-- état visible par le vendeur (sans jeton)
create or replace function public.seller_ad_connections() returns jsonb
language sql stable security definer set search_path to 'public' as $$
  select coalesce(jsonb_object_agg(x.provider, x.j), '{}'::jsonb) from (
    select distinct on (provider) provider, jsonb_build_object('status', status, 'ad_account_id', ad_account_id, 'ad_account_name', ad_account_name,
      'pixel_id', pixel_id, 'pixel_name', pixel_name, 'updated_at', updated_at, 'state', case when status = 'authorized' then state end,
      'accounts', case when status = 'authorized' then accounts end) j
    from seller_ad_connections where owner_id = auth.uid() and status in ('authorized', 'connected')
    order by provider, updated_at desc) x
$$;
revoke all on function public.seller_ad_connections() from public, anon;
grant execute on function public.seller_ad_connections() to authenticated;

create or replace function public.seller_ad_disconnect(_provider text) returns void
language sql security definer set search_path to 'public' as $$
  update seller_ad_connections set status = 'disconnected', access_token = null, updated_at = now()
  where owner_id = auth.uid() and provider = _provider and status in ('authorized', 'connected');
$$;
revoke all on function public.seller_ad_disconnect(text) from public, anon;
grant execute on function public.seller_ad_disconnect(text) to authenticated;
