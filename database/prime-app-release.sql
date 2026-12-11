-- =====================================================================
-- Application Prime : annonce automatique des nouvelles versions.
-- Après chaque publication de l'APK, la fonction serveur « prime-app-release »
-- envoie une notification « Nouvelle version de Prime » aux livreurs dont
-- l'application est plus ancienne. Migration ADDITIVE.
-- =====================================================================
create table if not exists public.prime_app_releases (
  build integer primary key,
  published_at timestamptz,
  announced_at timestamptz not null default now(),
  notes jsonb,
  sent integer not null default 0
);
alter table public.prime_app_releases enable row level security;
revoke all on public.prime_app_releases from anon, authenticated;

-- Jetons des téléphones à prévenir : application plus ancienne que la nouvelle version,
-- et assez récente (>= _min) pour afficher la notification « mise à jour » (les plus anciennes
-- la confondraient avec une commande ; elles voient la fenêtre de mise à jour à l'ouverture).
create or replace function public.prime_release_targets(_build integer, _min integer)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(distinct t.token), '[]'::jsonb)
  from courier_push_tokens t
  join couriers c on c.id = t.courier_id and c.status = 'active'
  join lateral (select p.app_build from courier_phones p where p.courier_id = c.id order by p.last_seen_at desc nulls last limit 1) ph on true
  where ph.app_build >= _min and ph.app_build < _build
$$;
revoke all on function public.prime_release_targets(integer, integer) from public, anon, authenticated;
grant execute on function public.prime_release_targets(integer, integer) to service_role;
