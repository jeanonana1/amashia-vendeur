-- =====================================================================
-- Amachia Prime — Sécurité de la remise du colis, étape 6
-- Administration : alertes de sécurité, registre des remises (preuves),
-- examen des alertes, déblocage d'une remise. Accès réservé à la section
-- « livreurs », chaque consultation est journalisée. Migration ADDITIVE.
-- Rappel : une alerte n'est jamais une preuve, l'administrateur examine.
-- =====================================================================

-- La photo de prise en charge est visible par l'équipe autorisée (et par l'expéditeur, le livreur concerné)
create or replace function public.net_can_see_parcel_photo(_name text)
 RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
AS $function$
  select exists (
    select 1 from delivery_requests r
    where (r.parcel_photo = _name or r.pickup_proof_photo = _name) and (
      r.sender_user_id = auth.uid()
      or exists (select 1 from couriers c where c.user_id = auth.uid() and (c.id = r.courier_id or (r.carrier_id is not null and c.carrier_id = r.carrier_id)))
      or exists (select 1 from carriers k where k.owner_user_id = auth.uid() and k.id = r.carrier_id)
      or public.staff_can('livreurs')))
$function$;

-- Liste des alertes
create or replace function public.admin_security_alerts(_status text default null, _limit integer default 200)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_security_alerts');
  perform public.net_log('security_alerts_view', 'alert', null, coalesce(_status, 'toutes'));
  return coalesce((select jsonb_agg(x order by x->>'created_at' desc) from (
    select jsonb_build_object('id', a.id, 'kind', a.kind, 'status', a.status, 'detail', a.detail, 'created_at', a.created_at,
      'reviewed_at', a.reviewed_at, 'review_note', a.review_note,
      'reviewer', (select coalesce(s.full_name, s.email) from admin_staff s where s.user_id = a.reviewed_by),
      'request_id', a.request_id, 'tracking_code', r.tracking_code, 'request_status', r.status,
      'pickup_status', r.pickup_status, 'delivery_status', r.delivery_status,
      'sender_name', r.sender_name, 'sender_phone', r.sender_phone, 'recipient_name', r.recipient_name, 'recipient_phone', r.recipient_phone,
      'courier', (select jsonb_build_object('id', c.id, 'name', c.full_name, 'code', c.courier_code, 'phone', c.phone, 'photo', c.photo_url,
                    'company', (select name from carriers where id = c.carrier_id)) from couriers c where c.id = a.courier_id),
      'assigned', (select jsonb_build_object('name', c.full_name, 'code', c.courier_code, 'photo', c.photo_url) from couriers c where c.id = r.courier_id)) x
    from security_alerts a left join delivery_requests r on r.id = a.request_id
    where _status is null or a.status = _status
    order by a.created_at desc limit least(greatest(coalesce(_limit, 200), 1), 500)) t), '[]'::jsonb);
end $$;

-- Nombre d'alertes nouvelles (pastille du menu)
create or replace function public.admin_security_alerts_count()
returns integer language plpgsql stable security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_security_alerts_count');
  return (select count(*) from security_alerts where status = 'nouvelle');
end $$;

-- Registre complet des remises d'un envoi (preuves)
create or replace function public.admin_handover_events(_request uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r delivery_requests;
begin
  perform public.admin_guard('admin_handover_events');
  select * into r from delivery_requests where id = _request;
  if r.id is null then raise exception 'Envoi introuvable.'; end if;
  perform public.net_log('handover_events_view', 'request', r.id, r.tracking_code);
  return jsonb_build_object('tracking_code', r.tracking_code, 'status', r.status, 'pickup_status', r.pickup_status, 'delivery_status', r.delivery_status,
    'pickup_lat', r.pickup_lat, 'pickup_lng', r.pickup_lng, 'scan_distance_m', r.pickup_scan_distance_m, 'delivery_distance_m', r.delivery_scan_distance_m,
    'proof_photo', r.pickup_proof_photo, 'parcel_photo', r.parcel_photo, 'high_value', r.high_value,
    'events', coalesce((select jsonb_agg(jsonb_build_object('at', e.created_at, 'type', e.type, 'method', e.method, 'courier', e.courier_name,
        'lat', e.lat, 'lng', e.lng, 'accuracy', e.accuracy, 'device_id', e.device_id, 'photo', e.photo_path, 'detail', e.detail) order by e.id)
      from handover_events e where e.request_id = r.id), '[]'::jsonb));
end $$;

-- Examen d'une alerte (le statut seul change ; l'alerte n'est jamais supprimée)
create or replace function public.admin_review_security_alert(_id bigint, _status text, _note text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_review_security_alert');
  if _status not in ('nouvelle', 'en_examen', 'close') then raise exception 'Statut invalide.'; end if;
  update security_alerts set status = _status, reviewed_by = auth.uid(), reviewed_at = now(),
    review_note = coalesce(nullif(left(btrim(coalesce(_note, '')), 500), ''), review_note) where id = _id;
  if not found then raise exception 'Alerte introuvable.'; end if;
  perform public.net_log('security_alert_review', 'alert', null, _id::text || ' → ' || _status);
  return jsonb_build_object('ok', true);
end $$;

-- Débloquer une remise après examen (prise en charge ou livraison)
create or replace function public.admin_unblock_handover(_request uuid, _which text, _note text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r delivery_requests;
begin
  perform public.admin_guard('admin_unblock_handover');
  if length(btrim(coalesce(_note, ''))) < 5 then raise exception 'Indiquez le résultat de votre examen (motif du déblocage).'; end if;
  select * into r from delivery_requests where id = _request for update;
  if r.id is null then raise exception 'Envoi introuvable.'; end if;
  if _which = 'pickup' and r.pickup_status = 'bloque' then
    update delivery_requests set pickup_status = 'attente', pickup_alert_at = null, pickup_alert_kind = null, updated_at = now() where id = r.id;
    perform public.net_req_event(r.id, r.status, 'Remise débloquée par Amachia Prime après vérification');
  elsif _which = 'delivery' and r.delivery_status = 'bloque' then
    update delivery_requests set delivery_status = 'attente', delivery_alert_at = null, delivery_alert_kind = null, value_pin_fails = 0, updated_at = now() where id = r.id;
    perform public.net_req_event(r.id, r.status, 'Livraison débloquée par Amachia Prime après vérification');
  else
    raise exception 'Rien à débloquer.';
  end if;
  insert into handover_events (request_id, actor_user, type, detail) values (r.id, auth.uid(), 'admin_unblock', jsonb_build_object('etape', _which, 'note', left(btrim(_note), 500)));
  perform public.net_log('handover_unblock', 'request', r.id, _which || ' : ' || left(btrim(_note), 200));
  return jsonb_build_object('ok', true);
end $$;

insert into admin_fn_sections (fn, sections) values
  ('admin_security_alerts', array['livreurs']), ('admin_security_alerts_count', array['livreurs']),
  ('admin_handover_events', array['livreurs']), ('admin_review_security_alert', array['livreurs']),
  ('admin_unblock_handover', array['livreurs'])
on conflict (fn) do update set sections = excluded.sections;

grant execute on function public.admin_security_alerts(text, integer), public.admin_security_alerts_count(), public.admin_handover_events(uuid),
  public.admin_review_security_alert(bigint, text, text), public.admin_unblock_handover(uuid, text, text) to authenticated;
revoke execute on function public.admin_security_alerts(text, integer), public.admin_security_alerts_count(), public.admin_handover_events(uuid),
  public.admin_review_security_alert(bigint, text, text), public.admin_unblock_handover(uuid, text, text) from anon;
