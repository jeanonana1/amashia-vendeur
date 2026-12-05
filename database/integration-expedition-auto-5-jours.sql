-- Commandes expédiées par agence (hors Yaoundé / Douala) : 5 jours après le dépôt du colis à l'agence, les étapes
-- restantes (en route → arrivée à l'agence → retirée par le client) sont confirmées automatiquement si l'admin ne
-- l'a pas fait. Délai réglable (platform_settings.ship_auto_confirm_days). Vérification chaque heure.
alter table public.platform_settings add column if not exists ship_auto_confirm_days integer not null default 5 check (ship_auto_confirm_days between 1 and 60);
alter table public.orders add column if not exists ship_auto_confirmed_at timestamptz;

create or replace function public.ship_auto_confirm_tick() returns integer
language plpgsql security definer set search_path to 'public' as $$
declare r record; n int := 0; days int;
begin
  select coalesce(ship_auto_confirm_days, 5) into days from platform_settings where id = 1;
  for r in
    select o.id, o.city, o.status, d.delivered_at
      from orders o join lateral (select * from deliveries x where x.order_id = o.id order by x.assigned_at desc nulls last limit 1) d on true
     where o.shipping_mode = 'agency' and o.status <> 'Annulée' and o.ship_collected_at is null
       and d.status = 'delivered' and d.delivered_at < now() - make_interval(days => days)
  loop
    update orders set ship_shipped_at = coalesce(ship_shipped_at, now()), ship_arrived_at = coalesce(ship_arrived_at, now()),
      ship_collected_at = now(), ship_auto_confirmed_at = now(), updated_at = now() where id = r.id;
    perform add_order_event(r.id, 'agency_shipped', 'En route vers ' || coalesce(r.city, 'votre ville'));
    perform add_order_event(r.id, 'agency_arrived', 'Arrivée à l''agence de ' || coalesce(r.city, 'votre ville') || ' : prête à être retirée');
    perform add_order_event(r.id, 'collected', format('Retirée par le client (confirmé automatiquement %s jours après le dépôt à l''agence)', days));
    if r.status <> 'Livrée' then perform courier_set_order_status(r.id, 'delivered'); end if;
    n := n + 1;
  end loop;
  return n;
end $$;
revoke all on function public.ship_auto_confirm_tick() from public, anon, authenticated;

select cron.unschedule('ship-auto-confirm') where exists (select 1 from cron.job where jobname = 'ship-auto-confirm');
select cron.schedule('ship-auto-confirm', '13 * * * *', 'select public.ship_auto_confirm_tick()');
