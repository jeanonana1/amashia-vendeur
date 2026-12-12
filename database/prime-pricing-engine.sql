-- MODÈLE ÉCONOMIQUE — Étape 1 : moteur de prix centralisé Amachia Prime (prix fixés par Amachia, réglables en admin).
-- Prix P = prise en charge + km × tarif, × taille du colis, × véhicule, + express %, + fragile %, arrondi, minimum,
--          + supplément « longue distance » (livreur loin du point de retrait) entre 300 et 500 FCFA.
-- Le client paie P + frais de service (5 %). Commission Amachia : 10 % de P. Tout est additif.

create table if not exists public.prime_pricing (
  id int primary key default 1 check (id = 1),
  base_fee int not null default 500,               -- prise en charge (FCFA)
  per_km int not null default 150,                 -- tarif au km
  road_factor numeric not null default 1.3,        -- distance à vol d'oiseau × facteur = distance par la route
  min_price int not null default 1000,             -- prix minimum d'une course
  round_to int not null default 50,                -- arrondi au multiple supérieur
  size_coef jsonb not null default '{"petit": 1, "moyen": 1.3, "volumineux": 1.8}',
  vehicle_coef jsonb not null default '{"moto": 1, "voiture": 1.5}',
  express_pct numeric not null default 30,
  fragile_pct numeric not null default 15,         -- colis fragile : légèrement plus cher
  surge_from_km numeric not null default 3,        -- supplément si le livreur est à plus de X km du retrait
  surge_full_km numeric not null default 8,        -- … supplément maximum à partir de Y km
  surge_min int not null default 300,
  surge_max int not null default 500,
  commission_pct numeric not null default 10,
  service_fee_pct numeric not null default 5,
  cash_service_from_credit boolean not null default true, -- paiement en espèces : les 5 % sont aussi prélevés sur le crédit
  max_parcel_kg numeric not null default 50,       -- poids maximum d'un colis
  max_load_kg numeric not null default 50,         -- charge maximum d'un livreur (somme de ses colis en cours)
  credit_low_alert int not null default 300,
  credit_min_topup int not null default 500,
  credit_welcome int not null default 1000,
  internal_bonus int not null default 500,         -- prime par course des livreurs internes
  updated_at timestamptz not null default now(),
  updated_by uuid
);
insert into public.prime_pricing (id) values (1) on conflict (id) do nothing;
alter table public.prime_pricing enable row level security;

alter table public.cm_districts add column if not exists lat double precision, add column if not exists lng double precision, add column if not exists geo_source text;

alter table public.delivery_requests
  add column if not exists weight_kg numeric, add column if not exists weight_estimated boolean,
  add column if not exists fragile boolean not null default false,
  add column if not exists vehicle text, add column if not exists express boolean not null default false,
  add column if not exists dropoff_lat double precision, add column if not exists dropoff_lng double precision,
  add column if not exists distance_km numeric, add column if not exists price_base int, add column if not exists surge int,
  add column if not exists service_fee int, add column if not exists total_price int,
  add column if not exists commission int, add column if not exists courier_amount int, add column if not exists pricing jsonb;

-- Calcul pur : distance de la course + options → détail du prix
create or replace function public.prime_price_calc(_km numeric, _size text, _fragile boolean, _vehicle text, _express boolean, _courier_km numeric)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare p prime_pricing; raw numeric; base int; s int := 0; t numeric; price int; fee int; com int; rnd int;
begin
  select * into p from prime_pricing where id = 1;
  rnd := greatest(p.round_to, 1);
  raw := p.base_fee + p.per_km * greatest(coalesce(_km, 0), 0);
  raw := raw * coalesce((p.size_coef ->> coalesce(_size, 'petit'))::numeric, 1);
  raw := raw * coalesce((p.vehicle_coef ->> coalesce(_vehicle, 'moto'))::numeric, 1);
  if coalesce(_express, false) then raw := raw * (1 + p.express_pct / 100); end if;
  if coalesce(_fragile, false) then raw := raw * (1 + p.fragile_pct / 100); end if;
  base := greatest(p.min_price, (ceil(raw / rnd) * rnd)::int);
  if _courier_km is not null and _courier_km > p.surge_from_km then
    t := least(1, (_courier_km - p.surge_from_km) / greatest(p.surge_full_km - p.surge_from_km, 0.1));
    s := least(p.surge_max, greatest(p.surge_min, (ceil((p.surge_min + (p.surge_max - p.surge_min) * t) / 50) * 50)::int));
  end if;
  price := base + s;
  fee := (ceil(price * p.service_fee_pct / 100 / 25) * 25)::int;       -- frais de service, arrondis à 25 FCFA
  com := round(price * p.commission_pct / 100)::int;
  return jsonb_build_object('km', round(coalesce(_km, 0), 1), 'base', base, 'surge', s, 'price', price, 'service_fee', fee, 'total', price + fee,
    'commission', com, 'courier_amount', price - com, 'courier_km', round(_courier_km, 1),
    'fragile', coalesce(_fragile, false), 'express', coalesce(_express, false), 'size', coalesce(_size, 'petit'), 'vehicle', coalesce(_vehicle, 'moto'),
    'rates', jsonb_build_object('commission_pct', p.commission_pct, 'service_fee_pct', p.service_fee_pct, 'fragile_pct', p.fragile_pct, 'express_pct', p.express_pct));
end $$;

-- Devis d'une course Prime : coordonnées (GPS ou centre du quartier) + livreur disponible le plus proche du retrait
create or replace function public.prime_quote(_p jsonb)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare pk cm_districts; dp cm_districts; plat float8; plng float8; dlat float8; dlng float8; km numeric; ckm numeric; w numeric; p prime_pricing;
begin
  select * into p from prime_pricing where id = 1;
  select * into pk from cm_districts where id = nullif(_p->>'pickup_district_id', '')::bigint and is_active;
  select * into dp from cm_districts where id = nullif(_p->>'dropoff_district_id', '')::bigint and is_active;
  if pk.id is null or dp.id is null then raise exception 'Choisissez les quartiers d''enlèvement et de livraison dans la liste.'; end if;
  w := nullif(replace(coalesce(_p->>'weight_kg', ''), ',', '.'), '')::numeric;
  if w is not null and w > p.max_parcel_kg then raise exception 'Colis trop lourd : % kg au maximum par colis.', p.max_parcel_kg; end if;
  plat := coalesce(nullif(_p->>'pickup_lat', '')::float8, pk.lat); plng := coalesce(nullif(_p->>'pickup_lng', '')::float8, pk.lng);
  dlat := coalesce(nullif(_p->>'dropoff_lat', '')::float8, dp.lat); dlng := coalesce(nullif(_p->>'dropoff_lng', '')::float8, dp.lng);
  if plat is not null and dlat is not null then km := public.geo_km(plat, plng, dlat, dlng) * p.road_factor; end if;
  ckm := nullif(_p->>'courier_km', '')::numeric;
  if ckm is null and plat is not null then
    select min(public.geo_km(plat, plng, c.last_lat, c.last_lng)) * p.road_factor into ckm from couriers c
    where c.status = 'active' and c.availability = 'available' and c.last_loc_at > now() - interval '10 minutes' and public.courier_ready(c)
      and (c.city is null or lower(c.city) = lower(pk.city));
  end if;
  return public.prime_price_calc(coalesce(km, 3), _p->>'parcel_size', coalesce((_p->>'fragile')::boolean, false), _p->>'vehicle',
    coalesce((_p->>'express')::boolean, false), ckm) || jsonb_build_object('distance_estimated', km is null, 'max_parcel_kg', p.max_parcel_kg);
end $$;
grant execute on function public.prime_quote(jsonb) to anon, authenticated;
revoke all on function public.prime_price_calc(numeric, text, boolean, text, boolean, numeric) from public, anon;
grant execute on function public.prime_price_calc(numeric, text, boolean, text, boolean, numeric) to authenticated;

-- Réglages publics nécessaires au formulaire (pas de données sensibles)
create or replace function public.prime_pricing_public()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('fragile_pct', fragile_pct, 'express_pct', express_pct, 'service_fee_pct', service_fee_pct, 'max_parcel_kg', max_parcel_kg,
    'size_coef', size_coef, 'vehicle_coef', vehicle_coef, 'surge_min', surge_min, 'surge_max', surge_max) from prime_pricing where id = 1
$$;
grant execute on function public.prime_pricing_public() to anon, authenticated;

-- Admin : lecture / enregistrement des tarifs et commissions
create or replace function public.admin_prime_pricing(_s jsonb default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare p prime_pricing; n numeric;
begin
  perform public.admin_guard('admin_prime_pricing');
  if _s is not null then
    select * into p from prime_pricing where id = 1;
    p.base_fee := coalesce((_s->>'base_fee')::int, p.base_fee); p.per_km := coalesce((_s->>'per_km')::int, p.per_km);
    p.road_factor := coalesce((_s->>'road_factor')::numeric, p.road_factor); p.min_price := coalesce((_s->>'min_price')::int, p.min_price);
    p.round_to := coalesce((_s->>'round_to')::int, p.round_to);
    p.size_coef := coalesce(_s->'size_coef', p.size_coef); p.vehicle_coef := coalesce(_s->'vehicle_coef', p.vehicle_coef);
    p.express_pct := coalesce((_s->>'express_pct')::numeric, p.express_pct); p.fragile_pct := coalesce((_s->>'fragile_pct')::numeric, p.fragile_pct);
    p.surge_from_km := coalesce((_s->>'surge_from_km')::numeric, p.surge_from_km); p.surge_full_km := coalesce((_s->>'surge_full_km')::numeric, p.surge_full_km);
    p.surge_min := coalesce((_s->>'surge_min')::int, p.surge_min); p.surge_max := coalesce((_s->>'surge_max')::int, p.surge_max);
    p.commission_pct := coalesce((_s->>'commission_pct')::numeric, p.commission_pct); p.service_fee_pct := coalesce((_s->>'service_fee_pct')::numeric, p.service_fee_pct);
    p.cash_service_from_credit := coalesce((_s->>'cash_service_from_credit')::boolean, p.cash_service_from_credit);
    p.max_parcel_kg := coalesce((_s->>'max_parcel_kg')::numeric, p.max_parcel_kg); p.max_load_kg := coalesce((_s->>'max_load_kg')::numeric, p.max_load_kg);
    p.credit_low_alert := coalesce((_s->>'credit_low_alert')::int, p.credit_low_alert); p.credit_min_topup := coalesce((_s->>'credit_min_topup')::int, p.credit_min_topup);
    p.credit_welcome := coalesce((_s->>'credit_welcome')::int, p.credit_welcome); p.internal_bonus := coalesce((_s->>'internal_bonus')::int, p.internal_bonus);
    -- garde-fous
    if p.base_fee < 0 or p.per_km < 0 or p.min_price < 0 or p.round_to not between 1 and 1000 then raise exception 'Montants invalides.'; end if;
    if p.road_factor not between 1 and 3 then raise exception 'Le facteur route doit être entre 1 et 3.'; end if;
    if p.commission_pct not between 0 and 50 or p.service_fee_pct not between 0 and 30 then raise exception 'Commission (0 à 50 %%) ou frais de service (0 à 30 %%) invalides.'; end if;
    if p.express_pct not between 0 and 300 or p.fragile_pct not between 0 and 200 then raise exception 'Majorations express / fragile invalides.'; end if;
    if p.surge_min < 0 or p.surge_max < p.surge_min then raise exception 'Le supplément maximum doit être supérieur ou égal au minimum.'; end if;
    if p.surge_full_km <= p.surge_from_km then raise exception 'La distance du supplément maximum doit dépasser la distance de départ.'; end if;
    if p.max_parcel_kg <= 0 or p.max_load_kg <= 0 then raise exception 'Poids maximum invalides.'; end if;
    if p.credit_low_alert < 0 or p.credit_min_topup < 100 or p.credit_welcome < 0 or p.internal_bonus < 0 then raise exception 'Réglages du crédit invalides.'; end if;
    for n in select value::numeric from jsonb_each_text(p.size_coef) union all select value::numeric from jsonb_each_text(p.vehicle_coef) loop
      if n not between 0.5 and 5 then raise exception 'Les coefficients doivent être entre 0,5 et 5.'; end if;
    end loop;
    p.updated_at := now(); p.updated_by := auth.uid();
    update prime_pricing set (base_fee, per_km, road_factor, min_price, round_to, size_coef, vehicle_coef, express_pct, fragile_pct, surge_from_km, surge_full_km,
      surge_min, surge_max, commission_pct, service_fee_pct, cash_service_from_credit, max_parcel_kg, max_load_kg, credit_low_alert, credit_min_topup, credit_welcome,
      internal_bonus, updated_at, updated_by) =
      (p.base_fee, p.per_km, p.road_factor, p.min_price, p.round_to, p.size_coef, p.vehicle_coef, p.express_pct, p.fragile_pct, p.surge_from_km, p.surge_full_km,
      p.surge_min, p.surge_max, p.commission_pct, p.service_fee_pct, p.cash_service_from_credit, p.max_parcel_kg, p.max_load_kg, p.credit_low_alert, p.credit_min_topup,
      p.credit_welcome, p.internal_bonus, p.updated_at, p.updated_by) where id = 1;
    perform public.net_log('prime_pricing_update', 'settings', null, null);
  end if;
  return (select to_jsonb(x) - 'id' from prime_pricing x where id = 1)
    || jsonb_build_object('examples', jsonb_build_array(
      public.prime_price_calc(2, 'petit', false, 'moto', false, null) || jsonb_build_object('label', 'Petit colis, 2 km'),
      public.prime_price_calc(5, 'moyen', false, 'moto', false, null) || jsonb_build_object('label', 'Colis moyen, 5 km'),
      public.prime_price_calc(5, 'moyen', true, 'moto', false, 6) || jsonb_build_object('label', 'Colis moyen fragile, 5 km, livreur à 6 km'),
      public.prime_price_calc(10, 'volumineux', false, 'voiture', true, 10) || jsonb_build_object('label', 'Volumineux en voiture, express, 10 km, livreur à 10 km')),
    'districts_geo', (select jsonb_build_object('total', count(*), 'located', count(*) filter (where lat is not null)) from cm_districts where is_active));
end $$;
revoke all on function public.admin_prime_pricing(jsonb) from public, anon;
grant execute on function public.admin_prime_pricing(jsonb) to authenticated;
insert into public.admin_fn_sections(fn, sections) values ('admin_prime_pricing', array['livreurs'])
  on conflict (fn) do update set sections = excluded.sections;
