-- Carte en direct (Suivi des livreurs) : position seule, rafraîchie toutes les 10 s, mêmes règles que la fiche
-- (service, pause de nuit, consentement). Journal : une ligne par administrateur et par livreur toutes les 15 min.
create or replace function public.admin_tracking_live(_courier uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers; duty boolean; pause boolean; live boolean; lastp record;
begin
  perform admin_guard('admin_tracking_live');
  select * into c from couriers where id = _courier;
  if c.id is null then raise exception 'Livreur introuvable.'; end if;
  if not exists (select 1 from tracking_access_log where admin_id = auth.uid() and courier_id = c.id and at > now() - interval '15 minutes') then
    insert into tracking_access_log (admin_id, courier_id, action, reason) values (auth.uid(), c.id, 'view_courier', 'Carte en direct (Suivi des livreurs)');
  end if;
  duty := courier_on_duty(c.id); pause := tracking_in_pause(now());
  live := duty and not pause and courier_consent_ok(c.id);
  select lat, lng, recorded_at into lastp from driver_locations where courier_id = c.id order by recorded_at desc limit 1;
  return jsonb_build_object('id', c.id, 'name', c.full_name, 'code', c.courier_code, 'live', live,
    'status_text', case when live then 'En service' when duty and pause then 'Localisation suspendue (pause de nuit)' when duty then 'En service, localisation non partagée' else 'Hors service' end,
    'position', case when live and c.last_lat is not null then jsonb_build_object('lat', c.last_lat, 'lng', c.last_lng, 'at', c.last_loc_at) end,
    'last_known', case when not live and lastp.lat is not null then jsonb_build_object('lat', lastp.lat, 'lng', lastp.lng, 'at', lastp.recorded_at) end);
end $$;
revoke all on function public.admin_tracking_live(uuid) from public, anon;
grant execute on function public.admin_tracking_live(uuid) to authenticated;
insert into public.admin_fn_sections(fn, sections) values ('admin_tracking_live', array['livreurs'])
  on conflict (fn) do update set sections = excluded.sections;
