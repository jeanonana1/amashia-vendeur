-- Amachia Prime : statistiques de l'espace livreur / entreprise sur la période choisie (filtre du tableau de bord)
create or replace function public.net_my_stats(_days int default 30) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare c couriers := public.net_my_courier(); k carriers := public.net_my_carrier(); since timestamptz;
begin
  since := case when coalesce(_days, 0) <= 0 then timestamptz '2000-01-01' else date_trunc('day', now()) - (_days - 1) * interval '1 day' end;
  if k.id is not null then return public.net_stats(null, k.id, since); end if;
  if c.id is not null then return public.net_stats(c.id, null, since); end if;
  raise exception 'Compte Amachia Prime introuvable.';
end $$;
revoke all on function public.net_my_stats(int) from public, anon;
grant execute on function public.net_my_stats(int) to authenticated;
