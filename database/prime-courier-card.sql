-- Amachia Prime : fiche du livreur visible par l'expéditeur ; documents des livreurs d'entreprise visibles dans l'admin
CREATE OR REPLACE FUNCTION public.admin_network_accounts(_status text DEFAULT NULL::text, _kind text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare since timestamptz := now() - interval '30 days';
begin
  perform public.admin_guard('admin_network_accounts');
  return coalesce((select jsonb_agg(x order by x->>'status' = 'en_attente' desc, x->>'created_at' desc) from (
    select jsonb_build_object('kind', 'independant', 'id', c.id, 'name', c.full_name, 'phone', c.phone, 'email', c.email, 'city', c.city,
      'status', c.network_status, 'transport', c.vehicle_type, 'vehicle_plate', c.vehicle_plate, 'momo', c.momo_number, 'momo_network', c.momo_network, 'momo_name', c.momo_name, 'birth_date', c.birth_date,
      'photo_url', c.photo_url, 'has_id', c.id_front_path is not null, 'has_id_back', c.id_back_path is not null, 'docs', coalesce((select jsonb_agg(x) from jsonb_object_keys(c.network_docs) x), '[]'::jsonb), 'created_at', c.created_at,
      'review_note', c.review_note, 'available', c.availability <> 'offline', 'courier_code', c.courier_code,
      'upgrade_pending', (select jsonb_build_object('company_id', k2.id, 'company_name', k2.name, 'status', k2.network_status) from carriers k2
        where k2.owner_user_id = c.user_id and c.user_id is not null and k2.network_status in ('en_attente', 'refuse') limit 1),
      'tariffs', (select count(*) from delivery_tariffs t where t.courier_id = c.id and t.price is not null),
      'stats', public.net_stats(c.id, null, since)) x
    from couriers c where c.network_kind = 'independant'
      and (_status is null or c.network_status = _status) and (_kind is null or _kind = 'independant')
    union all
    select jsonb_build_object('kind', 'entreprise', 'id', k.id, 'name', k.name, 'phone', k.phone, 'email', k.email, 'city', k.city,
      'status', k.network_status, 'rccm_niu', k.rccm_niu, 'manager_name', k.manager_name, 'momo', k.momo_number, 'momo_network', k.momo_network, 'momo_name', k.momo_name, 'birth_date', k.manager_birth_date,
      'logo_url', k.logo_url, 'has_rccm', k.rccm_path is not null, 'docs', coalesce((select jsonb_agg(x) from jsonb_object_keys(k.network_docs) x), '[]'::jsonb), 'created_at', k.created_at, 'review_note', k.review_note,
      'couriers', (select count(*) from couriers where carrier_id = k.id),
      'tariffs', (select count(*) from delivery_tariffs t where t.carrier_id = k.id and t.price is not null),
      'stats', public.net_stats(null, k.id, since),
      -- livreurs ajoutés par l'entreprise, avec leurs documents (vérifiables par l'équipe Amachia Prime)
      'team', (select coalesce(jsonb_agg(jsonb_build_object('id', t.id, 'name', t.full_name, 'phone', t.phone, 'photo_url', t.photo_url, 'transport', t.vehicle_type,
          'vehicle_plate', t.vehicle_plate, 'courier_code', t.courier_code, 'imei', t.imei, 'device', t.bound_device_label, 'disabled', t.company_disabled,
          'activated', t.user_id is not null, 'created_at', t.created_at,
          'docs', (select coalesce(jsonb_agg(x), '[]'::jsonb) from (
            select 'id_front' x where t.id_front_path is not null union all select 'id_back' where t.id_back_path is not null
            union all select key from jsonb_object_keys(coalesce(t.network_docs, '{}'::jsonb)) key where key not in ('id_front', 'id_back')) d))
          order by t.created_at desc), '[]'::jsonb)
        from couriers t where t.carrier_id = k.id and t.network_kind = 'entreprise'),
      -- passage d'un livreur indépendant en entreprise : son ancien compte
      'upgrade_from', (select jsonb_build_object('courier_id', u.id, 'name', u.full_name, 'courier_code', u.courier_code, 'phone', u.phone,
          'transport', u.vehicle_type, 'status', u.network_status, 'kind', u.network_kind, 'since', u.created_at,
          'delivered', (select count(*) from deliveries x where x.courier_id = u.id and x.status = 'delivered')
            + (select count(*) from delivery_requests y where y.courier_id = u.id and y.status = 'livre'))
        from couriers u where u.user_id = k.owner_user_id and u.created_at < k.created_at
          and (u.network_kind = 'independant' or u.carrier_id = k.id) order by u.created_at limit 1))
    from carriers k where k.network_status is not null
      and (_status is null or k.network_status = _status) and (_kind is null or _kind = 'entreprise')) s), '[]'::jsonb);
end $function$;

CREATE OR REPLACE FUNCTION public.net_request_json(r delivery_requests, _full boolean)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select jsonb_build_object('tracking_code', r.tracking_code, 'status', r.status, 'price', r.price, 'parcel_size', r.parcel_size,
    'pickup_district', pk.name, 'dropoff_district', dp.name, 'city', dp.city, 'scheduled_at', r.scheduled_at, 'created_at', r.created_at,
    'accepted_at', r.accepted_at, 'picked_at', r.picked_at, 'delivered_at', r.delivered_at, 'cancelled_at', r.cancelled_at, 'cancel_reason', r.cancel_reason,
    'payment_method', r.payment_method, 'waiting_amachia', r.status = 'en_attente' and r.courier_id is null and r.carrier_id is null,
    'provider', case when r.status in ('accepte', 'en_route', 'livre') then jsonb_build_object(
        'name', coalesce(k.name, split_part(c.full_name, ' ', 1)), 'courier', case when r.carrier_id is not null then split_part(c.full_name, ' ', 1) end,
        'transport', c.vehicle_type, 'photo', coalesce(c.photo_url, k.logo_url),
        -- fiche du livreur pour l'expéditeur : photo, nom, entreprise ou indépendant, identifiant, véhicule
        'courier_photo', c.photo_url, 'company', k.name, 'company_logo', k.logo_url,
        'kind', case when r.carrier_id is not null then 'entreprise' else 'independant' end,
        'full_name', case when _full then c.full_name else split_part(c.full_name, ' ', 1) end,
        'courier_code', case when _full then c.courier_code end, 'plate', c.vehicle_plate,
        'phone', case when _full and r.status in ('accepte', 'en_route') then c.phone end,
        'distance_km', case when r.status = 'accepte' then round(public.net_km(r.pickup_lat, r.pickup_lng, cp.lat, cp.lng)::numeric, 1) end,
        'eta_min', case when r.status = 'accepte' then public.net_eta_min(public.net_km(r.pickup_lat, r.pickup_lng, cp.lat, cp.lng), c.vehicle_type) end) end,
    'location_shared', r.pickup_lat is not null,
    'events', (select jsonb_agg(jsonb_build_object('status', e.status, 'label', e.label, 'at', e.at) order by e.at) from delivery_request_events e where e.request_id = r.id))
    || case when _full then jsonb_build_object('sender_name', r.sender_name, 'recipient_name', r.recipient_name, 'recipient_phone', r.recipient_phone,
         'pickup_address', r.pickup_address, 'pickup_lat', r.pickup_lat, 'pickup_lng', r.pickup_lng, 'pickup_loc_at', r.pickup_loc_at, 'dropoff_address', r.dropoff_address, 'parcel_description', r.parcel_description, 'parcel_photo', r.parcel_photo, 'note', r.note) else '{}'::jsonb end
  from cm_districts pk
  join cm_districts dp on dp.id = r.dropoff_district_id
  left join couriers c on c.id = r.courier_id
  left join carriers k on k.id = r.carrier_id
  left join lateral (select * from public.net_courier_pos(c)) cp on true
  where pk.id = r.pickup_district_id
$function$;
