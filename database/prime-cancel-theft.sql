-- Annuler une déclaration de vol / colis détourné (colis retrouvé, déclaration par erreur…) :
-- retour à la situation d'avant la déclaration. Compte débloqué (sauf autre incident ouvert), gains dégelés,
-- téléphone relié de nouveau (s'il n'a pas été relié à un autre compte entre-temps), alertes closes,
-- incident clos avec la raison. Rien n'est supprimé : l'historique de l'incident reste consultable. Additif.
create or replace function public.admin_cancel_theft(_incident uuid, _outcome text, _note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare i security_incidents; c couriers; h record; restored boolean := false; still_open int; label text;
begin
  perform public.admin_guard('admin_cancel_theft');
  if coalesce(_outcome, '') not in ('retrouve', 'erreur', 'autre') then raise exception 'Choisissez la raison de l''annulation.'; end if;
  if _outcome = 'autre' and length(btrim(coalesce(_note, ''))) < 5 then raise exception 'Expliquez la raison de l''annulation.'; end if;
  select * into i from security_incidents where id = _incident for update;
  if i.id is null then raise exception 'Incident introuvable.'; end if;
  if i.status = 'clos' then raise exception 'Cet incident est déjà clos.'; end if;
  select * into c from couriers where id = i.courier_id;
  label := case _outcome when 'retrouve' then 'Colis retrouvé' when 'erreur' then 'Déclaration faite par erreur' else 'Déclaration annulée' end;

  -- téléphone : celui qui était relié au moment de la déclaration
  select * into h from device_change_history
   where courier_id = c.id and actor = 'admin' and new_device_id is null and old_device_id is not null
     and at between i.created_at - interval '2 minutes' and i.created_at + interval '2 minutes'
   order by at desc limit 1;
  if h.old_device_id is not null and c.bound_device_id is null
     and not exists (select 1 from couriers x where x.bound_device_id = h.old_device_id and x.id <> c.id) then
    update couriers set bound_device_id = h.old_device_id, bound_device_label = h.old_label, bound_at = now() where id = c.id;
    update courier_session_devices set registered = true, updated_at = now() where courier_id = c.id and device_id = h.old_device_id;
    insert into device_change_history (courier_id, old_device_id, old_label, new_device_id, new_label, old_imei, new_imei, actor, changed_by)
    values (c.id, null, null, h.old_device_id, h.old_label, c.imei, c.imei, 'admin', auth.uid());
    restored := true;
  end if;

  update security_incidents set status = 'clos', closed_at = now(),
    closing_note = left(label || coalesce(' : ' || nullif(btrim(coalesce(_note, '')), ''), '') || ' — retour à la situation initiale', 1000)
  where id = i.id;
  insert into security_incident_events (incident_id, action, note, by_user)
  values (i.id, 'annule', left(label || coalesce(' : ' || nullif(btrim(coalesce(_note, '')), ''), '') || case when restored then ' · téléphone relié de nouveau' else '' end, 1000), auth.uid());

  -- débloquer seulement si aucun autre incident n'est encore ouvert pour ce livreur
  select count(*) into still_open from security_incidents where courier_id = c.id and status <> 'clos' and id <> i.id;
  if still_open = 0 then
    update couriers set status = 'active', blocked_at = null, blocked_reason = null, earnings_frozen = false, frozen_at = null where id = c.id;
  end if;
  update security_alerts set status = 'close'
   where courier_id = c.id and status <> 'close' and (kind = 'incident_declare' or (i.request_id is not null and request_id = i.request_id));
  perform public.net_log('security_incident_cancel', 'incident', i.id, i.ref || ' → ' || label);
  return jsonb_build_object('ok', true, 'ref', i.ref, 'unblocked', still_open = 0, 'device_restored', restored, 'other_open', still_open);
end $$;
revoke all on function public.admin_cancel_theft(uuid, text, text) from public, anon;
grant execute on function public.admin_cancel_theft(uuid, text, text) to authenticated;
insert into public.admin_fn_sections(fn, sections) values ('admin_cancel_theft', array['livreurs'])
  on conflict (fn) do update set sections = excluded.sections;
