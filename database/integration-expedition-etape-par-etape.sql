-- Expédition par agence : les étapes suivantes démarrent SEULEMENT quand le livreur a confirmé le dépôt à l'agence,
-- puis avancent une par une (si l'admin ne l'a pas déjà fait) :
--   1 jour après le dépôt  → « En route vers <ville> »
--   3 jours après le dépôt → « Arrivée à l'agence de <ville> »
--   5 jours après le dépôt → « Retirée par le client »
-- Délais réglables (platform_settings). Vérification chaque heure (tâche « ship-auto-confirm »).
alter table public.platform_settings add column if not exists ship_auto_shipped_days integer not null default 1 check (ship_auto_shipped_days between 0 and 60);
alter table public.platform_settings add column if not exists ship_auto_arrived_days integer not null default 3 check (ship_auto_arrived_days between 0 and 60);

create or replace function public.ship_auto_confirm_tick() returns integer
language plpgsql security definer set search_path to 'public' as $$
declare r record; n int := 0; s platform_settings; dsh int; dar int; dco int;
begin
  select * into s from platform_settings where id = 1;
  dsh := coalesce(s.ship_auto_shipped_days, 1); dar := greatest(coalesce(s.ship_auto_arrived_days, 3), dsh); dco := greatest(coalesce(s.ship_auto_confirm_days, 5), dar);
  for r in
    select o.id, o.city, o.status, o.ship_shipped_at, o.ship_arrived_at, d.delivered_at
      from orders o join lateral (select * from deliveries x where x.order_id = o.id order by x.assigned_at desc nulls last limit 1) d on true
     where o.shipping_mode = 'agency' and o.status <> 'Annulée' and o.ship_collected_at is null
       and d.status = 'delivered' and d.delivered_at is not null   -- dépôt à l'agence confirmé par le livreur
  loop
    if r.ship_shipped_at is null and r.delivered_at < now() - make_interval(days => dsh) then
      update orders set ship_shipped_at = now(), ship_auto_confirmed_at = now(), updated_at = now() where id = r.id;
      perform add_order_event(r.id, 'agency_shipped', 'En route vers ' || coalesce(r.city, 'votre ville'));
      n := n + 1;
    elsif r.ship_shipped_at is not null and r.ship_arrived_at is null and r.delivered_at < now() - make_interval(days => dar) then
      update orders set ship_arrived_at = now(), ship_auto_confirmed_at = now(), updated_at = now() where id = r.id;
      perform add_order_event(r.id, 'agency_arrived', 'Arrivée à l''agence de ' || coalesce(r.city, 'votre ville') || ' : prête à être retirée');
      n := n + 1;
    elsif r.ship_arrived_at is not null and r.delivered_at < now() - make_interval(days => dco) then
      update orders set ship_collected_at = now(), ship_auto_confirmed_at = now(), updated_at = now() where id = r.id;
      perform add_order_event(r.id, 'collected', 'Retirée par le client');
      if r.status <> 'Livrée' then perform courier_set_order_status(r.id, 'delivered'); end if;
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;
revoke all on function public.ship_auto_confirm_tick() from public, anon, authenticated;
