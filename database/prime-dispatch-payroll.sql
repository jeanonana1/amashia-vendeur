-- MODÈLE ÉCONOMIQUE — Étape 6 : attribution et versements.
-- Colis de valeur (valeur déclarée ≥ seuil réglable) : en priorité aux livreurs internes, puis aux externes les mieux notés ;
-- courses standard : le livreur disponible le plus proche. Externes sans crédit suffisant et livreurs à la charge maximum : exclus
-- (déjà en place à l'étape 4). Récapitulatif de la paie des internes (salaire de base + primes par course). Additif.
alter table public.prime_pricing add column if not exists valuable_from int not null default 50000;

CREATE OR REPLACE FUNCTION public.net_request_assign(_req uuid, _tariff uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare r delivery_requests; o record; cc couriers; tries int := 0; capped boolean := true; best boolean := false; cap_hit boolean := false;
  skipped uuid[] := '{}'; mx int := public.courier_max_active(); city text; need int; ic couriers; valuable boolean;
begin
  select * into r from delivery_requests where id = _req for update;
  if r.id is null or r.status <> 'en_attente' then return; end if;
  select d.city into city from cm_districts d where d.id = r.pickup_district_id;
  need := public.credit_need_request(r);
  -- colis de valeur : en priorité aux livreurs internes, puis aux externes les mieux notés
  valuable := coalesce(r.declared_value, 0) >= (select valuable_from from prime_pricing where id = 1);
  loop
    tries := tries + 1;
    exit when tries > 30;
    select * into o from public.net_request_offers_raw(r.pickup_district_id, r.dropoff_district_id, r.parcel_size, r.tried || skipped, r.pickup_lat, r.pickup_lng) x
      where (_tariff is null or tries > 1 or x.tariff_id = _tariff)
        and (not best or x.distance_km is null or x.distance_km <= 10)
      order by case when valuable then (select (c2.driver_type = 'interne')::int from couriers c2 where c2.id = x.courier_id) end desc nulls last,
               case when valuable and x.courier_id is not null then (public.courier_reputation(x.courier_id)->>'score')::numeric end desc nulls last,
               case when best then x.done end desc nulls last, x.distance_km nulls last, x.price, x.covers_pickup desc, x.done desc limit 1;
    if o.tariff_id is null then
      -- mode Lancement : aucun livreur assez expérimenté → meilleur livreur proche (le plus de livraisons réussies, le plus ancien)
      if cap_hit and capped and public.security_city_mode(city) = 'lancement' then
        capped := false; best := true; skipped := '{}'; continue;
      end if;
      update delivery_requests set tariff_id = null, courier_id = null, carrier_id = null, respond_before = null, updated_at = now() where id = r.id;
      perform public.net_req_event(r.id, 'en_attente', case when cap_hit then 'Colis de valeur : recherche d''un livreur suffisamment expérimenté' else 'Recherche d''un livreur par l''équipe Amachia Prime' end);
      return;
    end if;
    if o.carrier_id is null then
      -- livreur indépendant : déjà 3 courses en cours, ou plafond de valeur trop bas → offre suivante
      if public.courier_active_count(o.courier_id) >= mx then skipped := skipped || o.courier_id; continue; end if;
      -- crédit insuffisant (externe) ou charge maximum atteinte : offre suivante
      select * into ic from couriers where id = o.courier_id;
      if public.courier_take_block(ic, need, r.weight_kg) is not null then skipped := skipped || o.courier_id; continue; end if;
      if capped and r.value_approved_at is null and coalesce(r.declared_value, 0) > coalesce(public.courier_cap(o.courier_id), 2147483647) then
        skipped := skipped || o.courier_id; cap_hit := true; continue;
      end if;
      update delivery_requests set tariff_id = o.tariff_id, courier_id = o.courier_id, carrier_id = null,
        respond_before = now() + interval '10 minutes', tried = tried || o.courier_id, updated_at = now() where id = r.id;
      perform public.net_req_event(r.id, 'en_attente', 'Demande envoyée à ' || o.name || coalesce(' (à ' || o.distance_km::text || ' km)', ''));
      return;
    end if;
    -- offre d'une entreprise : son livreur le plus adapté (le plus proche ; en secours Lancement : le plus expérimenté)
    select c.* into cc from couriers c left join lateral public.net_courier_pos(c) p on true
    where c.carrier_id = o.carrier_id and public.courier_ready(c) and not c.company_disabled and c.user_id is not null
      and c.availability <> 'offline' and not (c.id = any(r.tried)) and public.courier_active_count(c.id) < mx
      and (not capped or r.value_approved_at is not null or coalesce(r.declared_value, 0) <= coalesce(public.courier_cap(c.id), 2147483647))
      and not (r.parcel_size = 'volumineux' and c.vehicle_type in ('velo', 'pied'))
      and public.courier_take_block(c, need, r.weight_kg) is null
    order by case when valuable then (c.driver_type = 'interne')::int end desc nulls last,
      case when valuable then (public.courier_reputation(c.id)->>'score')::numeric end desc nulls last,
      case when best then public.courier_delivered_count(c.id) end desc nulls last, case when best then c.created_at end asc nulls last,
      public.net_km(r.pickup_lat, r.pickup_lng, p.lat, p.lng) nulls last, c.last_seen_at desc nulls last limit 1;
    if cc.id is not null then
      update delivery_requests set tariff_id = o.tariff_id, courier_id = cc.id, carrier_id = o.carrier_id,
        respond_before = now() + interval '10 minutes', tried = tried || cc.id, updated_at = now() where id = r.id;
      perform public.net_req_event(r.id, 'en_attente', 'Demande envoyée à ' || split_part(cc.full_name, ' ', 1) || ' (' || o.name || ')');
      return;
    end if;
    -- personne dans cette entreprise : était-ce à cause du plafond ?
    if capped and exists (select 1 from couriers c where c.carrier_id = o.carrier_id and public.courier_ready(c) and not c.company_disabled and c.user_id is not null
        and c.availability <> 'offline' and not (c.id = any(r.tried)) and public.courier_active_count(c.id) < mx) then cap_hit := true; end if;
    skipped := skipped || o.carrier_id;
  end loop;
end $function$

;

-- Paie des livreurs internes pour un mois : salaire de base + prime × courses livrées (Prime + marketplace)
create or replace function public.admin_internal_payroll(_month date default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare m0 date := date_trunc('month', coalesce(_month, current_date))::date; m1 date; def int;
begin
  perform public.admin_guard('admin_internal_payroll');
  m1 := (m0 + interval '1 month')::date;
  select internal_bonus into def from prime_pricing where id = 1;
  return jsonb_build_object('month', m0, 'couriers', coalesce((select jsonb_agg(x order by x->>'name') from (
    select jsonb_build_object('id', c.id, 'name', c.full_name, 'code', c.courier_code, 'base_salary', coalesce(k.base_salary, 0),
      'bonus', coalesce(k.bonus_per_course, def), 'has_contract', k.courier_id is not null, 'frozen', c.earnings_frozen,
      'prime_courses', (select count(*) from delivery_requests r where r.courier_id = c.id and r.status = 'livre' and r.delivered_at >= m0 and r.delivered_at < m1),
      'market_courses', (select count(*) from deliveries d where d.courier_id = c.id and d.status = 'delivered' and d.delivered_at >= m0 and d.delivered_at < m1),
      'revenue', coalesce((select sum(coalesce(r.price_base, 0) + coalesce(r.surge, 0)) from delivery_requests r where r.courier_id = c.id and r.status = 'livre' and r.delivered_at >= m0 and r.delivered_at < m1), 0)) x
    from couriers c left join internal_contracts k on k.courier_id = c.id
    where c.driver_type = 'interne') s), '[]'::jsonb));
end $$;
revoke all on function public.admin_internal_payroll(date) from public, anon;
grant execute on function public.admin_internal_payroll(date) to authenticated;
insert into public.admin_fn_sections(fn, sections) values ('admin_internal_payroll', array['livreurs'])
  on conflict (fn) do update set sections = excluded.sections;

-- réglage du seuil « colis de valeur » depuis l'écran Tarifs et commissions
create or replace function public.admin_prime_valuable(_v int default null)
returns int language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_prime_pricing');
  if _v is not null then
    if _v < 0 or _v > 100000000 then raise exception 'Seuil invalide.'; end if;
    update prime_pricing set valuable_from = _v, updated_at = now(), updated_by = auth.uid() where id = 1;
  end if;
  return (select valuable_from from prime_pricing where id = 1);
end $$;
revoke all on function public.admin_prime_valuable(int) from public, anon;
grant execute on function public.admin_prime_valuable(int) to authenticated;
