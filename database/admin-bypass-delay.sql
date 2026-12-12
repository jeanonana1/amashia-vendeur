-- Contourner le délai de 2 jours d'un nouveau livreur : RÉSERVÉ AU SUPER ADMINISTRATEUR. Additif.
create or replace function public.admin_bypass_activation_delay(_courier uuid, _note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers;
begin
  perform public.admin_guard('admin_bypass_activation_delay');
  if not exists (select 1 from admin_staff s where s.user_id = auth.uid() and s.is_super and s.status = 'active') then
    raise exception 'Action réservée au super administrateur.' using errcode = '42501';
  end if;
  select * into c from couriers where id = _courier;
  if c.id is null then raise exception 'Livreur introuvable.'; end if;
  update couriers set active_from = now() where id = c.id;
  perform public.net_log('admin_bypass_activation_delay', 'courier', c.id, left(coalesce(_note, 'délai de 2 jours levé'), 200));
  return jsonb_build_object('ok', true, 'active_from', now());
end $$;
-- volontairement absente de admin_fn_sections : seul un super administrateur passe admin_guard
delete from admin_fn_sections where fn = 'admin_bypass_activation_delay';
grant execute on function public.admin_bypass_activation_delay(uuid, text) to authenticated;
revoke execute on function public.admin_bypass_activation_delay(uuid, text) from anon;

-- Activation demandée par le propriétaire : Jeremy ONANA (livreur indépendant), compte validé et délai levé
update public.couriers set network_status = 'actif', status = 'active', reviewed_at = now(),
  code_verified_at = coalesce(code_verified_at, now()), active_from = now()
where id = '1a94c75f-1e98-4135-9849-4df58f25e821' and network_kind = 'independant';
insert into public.network_access_log (actor, action, target_kind, target_id, detail)
values (null, 'admin_review_actif', 'independant', '1a94c75f-1e98-4135-9849-4df58f25e821', 'Activé à la demande du propriétaire (délai de 2 jours levé)');
