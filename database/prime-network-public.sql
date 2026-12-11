-- Amachia Prime : chiffres publics de la page d'accueil (données réelles, agrégées, sans donnée personnelle)
create or replace function public.net_public_stats()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'cities', (select count(distinct city) from cm_districts where is_active),
    'districts', (select count(*) from cm_districts where is_active),
    'deliveries', (select count(*) from deliveries where status = 'delivered'),
    'partners', (select count(*) from couriers where network_kind = 'independant' and network_status = 'actif')
              + (select count(*) from carriers where network_status = 'actif'),
    'covered', (select count(distinct t.district_id) from delivery_tariffs t where public.net_tariff_live(t))
  )
$$;
grant execute on function public.net_public_stats() to anon, authenticated;
