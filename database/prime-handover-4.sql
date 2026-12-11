-- =====================================================================
-- Amachia Prime — Sécurité de la remise du colis, étape 4
-- Approche du livreur en temps réel sur une carte, chez l'expéditeur.
-- Position transmise uniquement pendant la mission active (livreur en chemin),
-- uniquement à l'expéditeur (et au livreur lui-même). Aucune donnée modifiée.
-- =====================================================================
create or replace function public.net_request_json(r delivery_requests, _full boolean)
 RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public'
AS $function$
  select jsonb_build_object('tracking_code', r.tracking_code, 'status', r.status, 'price', r.price, 'parcel_size', r.parcel_size,
    'pickup_district', pk.name, 'dropoff_district', dp.name, 'city', dp.city, 'scheduled_at', r.scheduled_at, 'created_at', r.created_at,
    'accepted_at', r.accepted_at, 'picked_at', r.picked_at, 'delivered_at', r.delivered_at, 'cancelled_at', r.cancelled_at, 'cancel_reason', r.cancel_reason,
    'payment_method', r.payment_method, 'waiting_amachia', r.status = 'en_attente' and r.courier_id is null and r.carrier_id is null,
    'provider', case when r.status in ('accepte', 'en_route', 'livre') then jsonb_build_object(
        'name', coalesce(k.name, split_part(c.full_name, ' ', 1)), 'courier', case when r.carrier_id is not null then split_part(c.full_name, ' ', 1) end,
        'transport', c.vehicle_type, 'photo', coalesce(c.photo_url, k.logo_url),
        'courier_photo', c.photo_url, 'company', k.name, 'company_logo', k.logo_url,
        'kind', case when r.carrier_id is not null then 'entreprise' else 'independant' end,
        'full_name', case when _full then c.full_name else split_part(c.full_name, ' ', 1) end,
        'courier_code', case when _full then c.courier_code end, 'plate', c.vehicle_plate,
        'phone', case when _full and r.status in ('accepte', 'en_route') then c.phone end,
        'distance_km', case when r.status = 'accepte' then round(public.net_km(r.pickup_lat, r.pickup_lng, cp.lat, cp.lng)::numeric, 1) end,
        'eta_min', case when r.status = 'accepte' then public.net_eta_min(public.net_km(r.pickup_lat, r.pickup_lng, cp.lat, cp.lng), c.vehicle_type) end)
      -- approche en temps réel : position du livreur, seulement pour l'expéditeur et le livreur, seulement pendant l'approche
      || case when _full and r.status = 'accepte' and c.last_loc_at > now() - interval '15 minutes' then
           jsonb_build_object('live_lat', round(c.last_lat::numeric, 5), 'live_lng', round(c.last_lng::numeric, 5), 'live_at', c.last_loc_at) else '{}'::jsonb end end,
    'location_shared', r.pickup_lat is not null,
    'events', (select jsonb_agg(jsonb_build_object('status', e.status, 'label', e.label, 'at', e.at) order by e.at) from delivery_request_events e where e.request_id = r.id))
    || case when _full then jsonb_build_object('sender_name', r.sender_name, 'recipient_name', r.recipient_name, 'recipient_phone', r.recipient_phone,
         'pickup_address', r.pickup_address, 'pickup_lat', r.pickup_lat, 'pickup_lng', r.pickup_lng, 'pickup_loc_at', r.pickup_loc_at, 'dropoff_address', r.dropoff_address, 'parcel_description', r.parcel_description, 'parcel_photo', r.parcel_photo, 'note', r.note,
         'handover', jsonb_build_object('required', r.handover_required, 'status', r.pickup_status,
            'verified_at', r.pickup_verified_at, 'verified_method', r.pickup_verified_method, 'confirmed_at', r.pickup_confirmed_at,
            'alert_kind', case when r.pickup_alert_at > now() - interval '2 hours' then r.pickup_alert_kind end,
            'alert_at', case when r.pickup_alert_at > now() - interval '2 hours' then r.pickup_alert_at end,
            'codes_active', r.pickup_codes_exp > now(), 'proof_photo', r.pickup_proof_photo is not null)) else '{}'::jsonb end
  from cm_districts pk
  join cm_districts dp on dp.id = r.dropoff_district_id
  left join couriers c on c.id = r.courier_id
  left join carriers k on k.id = r.carrier_id
  left join lateral (select * from public.net_courier_pos(c)) cp on true
  where pk.id = r.pickup_district_id
$function$;
