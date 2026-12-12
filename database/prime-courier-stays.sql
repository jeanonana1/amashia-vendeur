-- Historique des lieux : chaque endroit où la position du livreur est restée la même (rayon 120 m)
-- pendant au moins 30 minutes, en mission ou hors mission, avec la durée passée sur place.
-- Calculé à partir des positions conservées (durée de conservation des réglages du suivi). Additif.
create or replace function public.admin_courier_stays(_courier uuid, _days int default 30, _min int default 30)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  r record; out jsonb := '[]'::jsonb;
  n int := 0; clat float8; clng float8; t0 timestamptz; t1 timestamptz; orders_ uuid[] := '{}'; miss bool := false;
  radius constant float8 := 0.12; maxgap constant interval := interval '3 hours';
begin
  perform public.admin_guard('admin_courier_stays');
  insert into tracking_access_log(admin_id, courier_id, action, reason) values (auth.uid(), _courier, 'view_stays', 'Historique des lieux (dossier)');
  for r in
    select lat, lng, recorded_at, order_id, delivery_id from driver_locations
    where courier_id = _courier and recorded_at > now() - make_interval(days => greatest(1, least(_days, 90)))
      and lat is not null and lng is not null and coalesce(accuracy, 0) <= 250
    order by recorded_at
  loop
    if n > 0 and public.geo_km(clat, clng, r.lat, r.lng) <= radius and r.recorded_at - t1 <= maxgap then
      clat := (clat * n + r.lat) / (n + 1); clng := (clng * n + r.lng) / (n + 1); n := n + 1; t1 := r.recorded_at;
    else
      if n > 0 and t1 - t0 >= make_interval(mins => _min) then
        out := out || jsonb_build_array(jsonb_build_object('lat', round(clat::numeric, 6), 'lng', round(clng::numeric, 6), 'from', t0, 'to', t1,
          'minutes', floor(extract(epoch from t1 - t0) / 60)::int, 'points', n, 'mission', miss,
          'orders', (select coalesce(jsonb_agg(distinct o.order_number), '[]'::jsonb) from orders o where o.id = any(orders_))));
      end if;
      n := 1; clat := r.lat; clng := r.lng; t0 := r.recorded_at; t1 := r.recorded_at; orders_ := '{}'; miss := false;
    end if;
    if r.order_id is not null and not r.order_id = any(orders_) then orders_ := orders_ || r.order_id; end if;
    if r.order_id is not null or r.delivery_id is not null then miss := true; end if;
  end loop;
  if n > 0 and t1 - t0 >= make_interval(mins => _min) then
    out := out || jsonb_build_array(jsonb_build_object('lat', round(clat::numeric, 6), 'lng', round(clng::numeric, 6), 'from', t0, 'to', t1,
      'minutes', floor(extract(epoch from t1 - t0) / 60)::int, 'points', n, 'mission', miss, 'ongoing', t1 > now() - interval '15 minutes',
      'orders', (select coalesce(jsonb_agg(distinct o.order_number), '[]'::jsonb) from orders o where o.id = any(orders_))));
  end if;
  return (select coalesce(jsonb_agg(e order by (e->>'from')::timestamptz desc), '[]'::jsonb) from jsonb_array_elements(out) e);
end $$;
revoke all on function public.admin_courier_stays(uuid, int, int) from public, anon;
grant execute on function public.admin_courier_stays(uuid, int, int) to authenticated;
insert into public.admin_fn_sections(fn, sections) values ('admin_courier_stays', array['livreurs'])
  on conflict (fn) do update set sections = excluded.sections;
