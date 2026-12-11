-- =====================================================================================
-- Amachia Prime : les commandes « Commander un livreur » vont directement au LIVREUR
-- (et non plus à l'interface de l'entreprise). Offre d'une entreprise → son livreur actif le plus proche
-- du colis reçoit la demande, l'accepte lui-même (application Prime ou espace web) ; sans réponse en 10 min
-- ou s'il décline → livreur suivant. L'entreprise suit en temps réel, sans intervenir.
-- (Les commandes du site client Amachia gardent leur circuit : confirmation par l'admin d'abord.)
-- =====================================================================================

-- compte livreur de l'utilisateur connecté, indépendant OU livreur d'entreprise
create or replace function public.net_courier_self() returns couriers
language sql stable security definer set search_path to 'public' as $$
  select * from couriers where user_id = auth.uid() and status = 'active' limit 1
$$;
revoke all on function public.net_courier_self() from public, anon;
grant execute on function public.net_courier_self() to authenticated;

create or replace function public.net_request_assign(_req uuid, _tariff uuid default null)
returns void language plpgsql security definer set search_path to 'public' as $$
declare r delivery_requests; o record; cc couriers; tries int := 0;
begin
  select * into r from delivery_requests where id = _req for update;
  if r.id is null or r.status <> 'en_attente' then return; end if;
  loop
    tries := tries + 1;
    exit when tries > 20;
    select * into o from public.net_request_offers_raw(r.pickup_district_id, r.dropoff_district_id, r.parcel_size, r.tried, r.pickup_lat, r.pickup_lng) x
      where (_tariff is null or tries > 1 or x.tariff_id = _tariff)
      order by x.distance_km nulls last, x.price, x.covers_pickup desc, x.done desc limit 1;
    if o.tariff_id is null then
      update delivery_requests set tariff_id = null, courier_id = null, carrier_id = null, respond_before = null, updated_at = now() where id = r.id;
      perform public.net_req_event(r.id, 'en_attente', 'Recherche d''un livreur par l''équipe Amachia Prime');
      return;
    end if;
    if o.carrier_id is null then
      update delivery_requests set tariff_id = o.tariff_id, courier_id = o.courier_id, carrier_id = null,
        respond_before = now() + interval '10 minutes', tried = tried || o.courier_id, updated_at = now() where id = r.id;
      perform public.net_req_event(r.id, 'en_attente', 'Demande envoyée à ' || o.name || coalesce(' (à ' || o.distance_km::text || ' km)', ''));
      return;
    end if;
    -- offre d'une entreprise : directement à son livreur actif le plus proche du colis (pas encore sollicité pour cet envoi)
    select c.* into cc from couriers c left join lateral public.net_courier_pos(c) p on true
    where c.carrier_id = o.carrier_id and c.status = 'active' and not c.company_disabled and c.user_id is not null
      and c.availability <> 'offline' and not (c.id = any(r.tried))
      and not (r.parcel_size = 'volumineux' and c.vehicle_type in ('velo', 'pied'))
    order by public.net_km(r.pickup_lat, r.pickup_lng, p.lat, p.lng) nulls last, c.last_seen_at desc nulls last limit 1;
    if cc.id is not null then
      update delivery_requests set tariff_id = o.tariff_id, courier_id = cc.id, carrier_id = o.carrier_id,
        respond_before = now() + interval '10 minutes', tried = tried || cc.id, updated_at = now() where id = r.id;
      perform public.net_req_event(r.id, 'en_attente', 'Demande envoyée à ' || split_part(cc.full_name, ' ', 1) || ' (' || o.name || ')');
      return;
    end if;
    -- aucun livreur disponible dans cette entreprise : on passe à l'offre suivante
    update delivery_requests set tried = tried || o.carrier_id where id = r.id returning * into r;
  end loop;
end $$;
revoke all on function public.net_request_assign(uuid, uuid) from public, anon, authenticated;

-- demandes du livreur (indépendant ou d'entreprise) ; l'entreprise voit celles de ses livreurs (lecture seule)
create or replace function public.net_requests_inbox() returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare c couriers := public.net_courier_self(); k carriers := public.net_my_carrier();
begin
  if c.id is null and k.id is null then raise exception 'Compte introuvable.'; end if;
  perform public.net_requests_tick();
  return coalesce((select jsonb_agg(public.net_request_json(r, true) || jsonb_build_object('id', r.id, 'respond_before', r.respond_before,
      'courier_id', r.courier_id, 'courier_name', (select full_name from couriers where id = r.courier_id), 'mine', c.id is not null and r.courier_id = c.id,
      'sender_phone', case when r.status in ('accepte', 'en_route') and c.id is not null and r.courier_id = c.id then r.sender_phone end,
      'recipient_phone', case when r.status in ('accepte', 'en_route') and c.id is not null and r.courier_id = c.id then r.recipient_phone end)
      order by (r.status = 'en_attente') desc, coalesce(r.scheduled_at, r.created_at))
    from delivery_requests r
    where ((c.id is not null and r.courier_id = c.id) or (k.id is not null and r.carrier_id = k.id))
      and (r.status in ('en_attente', 'accepte', 'en_route') or r.updated_at > now() - interval '3 days')), '[]'::jsonb);
end $$;

-- seul le livreur sollicité accepte ou décline
create or replace function public.net_request_respond(_id uuid, _accept boolean, _courier uuid default null)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare c couriers := public.net_courier_self(); r delivery_requests;
begin
  select * into r from delivery_requests where id = _id for update;
  if c.id is null then raise exception 'Seul le livreur sollicité peut accepter ou décliner une course (depuis l''application Prime ou son espace).'; end if;
  if r.id is null or r.courier_id is distinct from c.id then raise exception 'Cette demande ne vous est pas destinée.'; end if;
  if r.status <> 'en_attente' then raise exception 'Cette demande n''est plus en attente.'; end if;
  if not _accept then
    perform public.net_req_event(r.id, 'en_attente', 'Le livreur a décliné : recherche du suivant');
    update delivery_requests set respond_before = null where id = r.id;
    perform public.net_request_assign(r.id);
    return jsonb_build_object('ok', true);
  end if;
  if c.status <> 'active' or (c.network_kind = 'independant' and c.network_status <> 'actif') or c.company_disabled then raise exception 'Votre compte n''est pas actif.'; end if;
  update delivery_requests set status = 'accepte', accepted_at = now(), respond_before = null, updated_at = now() where id = r.id;
  perform public.net_req_event(r.id, 'accepte', 'Course acceptée par ' || split_part(c.full_name, ' ', 1));
  return jsonb_build_object('ok', true, 'courier', c.full_name);
end $$;

-- étapes : uniquement par le livreur de la course
create or replace function public.net_request_progress(_id uuid, _status text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare c couriers := public.net_courier_self(); r delivery_requests;
begin
  select * into r from delivery_requests where id = _id for update;
  if c.id is null or r.id is null or r.courier_id is distinct from c.id then raise exception 'Cette course ne vous est pas attribuée.'; end if;
  if _status = 'en_route' and r.status = 'accepte' then
    update delivery_requests set status = 'en_route', picked_at = now(), updated_at = now() where id = r.id;
    perform public.net_req_event(r.id, 'en_route', 'Colis récupéré, en route vers le destinataire');
  elsif _status = 'livre' and r.status = 'en_route' then
    update delivery_requests set status = 'livre', delivered_at = now(), updated_at = now() where id = r.id;
    perform public.net_req_event(r.id, 'livre', 'Colis remis au destinataire');
  else raise exception 'Étape invalide : la course doit d''abord être récupérée, puis livrée.'; end if;
  return jsonb_build_object('ok', true);
end $$;
