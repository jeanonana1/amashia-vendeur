-- Amachia Prime : l'admin voit les demandes de passage livreur indépendant → entreprise (ancien compte lié)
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
