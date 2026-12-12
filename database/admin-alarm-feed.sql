-- Flux léger des alertes à sonner dans l'admin (alarme SOS) : nouvelles alertes de sécurité.
-- Sans journalisation à chaque appel (interrogé toutes les 15 s). Additif.
create or replace function public.admin_alarm_feed() returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_alarm_feed');
  return coalesce((select jsonb_agg(jsonb_build_object('id', a.id, 'kind', a.kind, 'created_at', a.created_at,
      'courier', coalesce(a.detail->>'courier', (select full_name from couriers where id = a.courier_id)),
      'tracking_code', (select tracking_code from delivery_requests where id = a.request_id),
      'order_number', a.detail->>'order_number') order by a.created_at desc)
    from (select * from security_alerts where status = 'nouvelle' order by created_at desc limit 30) a), '[]'::jsonb);
end $$;
insert into admin_fn_sections (fn, sections) values ('admin_alarm_feed', array['livreurs']) on conflict (fn) do update set sections = excluded.sections;
grant execute on function public.admin_alarm_feed() to authenticated;
revoke execute on function public.admin_alarm_feed() from anon;
