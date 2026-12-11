-- =====================================================================
-- Amachia Prime — « Commander un livreur » (envois à la demande, expéditeurs)
-- + tarifs par défaut = prix fixés dans l'admin, + passage livreur indépendant → entreprise.
-- Additif. Le prix est TOUJOURS calculé ici à partir des tarifs (jamais accepté depuis le navigateur).
-- =====================================================================

-- prix par défaut d'un quartier = prix fixé dans l'admin (quartier, sinon ville, sinon tarif général)
create or replace function public.net_default_fee(_district bigint)
returns int language sql stable security definer set search_path = public as $$
  select coalesce(d.fee, (select z.fee from delivery_zones z where z.is_active and lower(z.city) = lower(d.city) limit 1),
                  (select s.shipping_fee from platform_settings s where s.id = 1), 1500)
  from cm_districts d where d.id = _district
$$;
grant execute on function public.net_default_fee(bigint) to anon, authenticated;

-- tarifs encore sans prix : on applique le prix de l'admin (le livreur peut ensuite le modifier)
update public.delivery_tariffs set price = public.net_default_fee(district_id), updated_at = now() where price is null;

-- ---------------------------------------------------------------------
-- 1. Table des envois à la demande
-- ---------------------------------------------------------------------
create table if not exists public.delivery_requests (
  id uuid primary key default gen_random_uuid(),
  tracking_code text not null unique,
  sender_user_id uuid not null references auth.users(id) on delete cascade,
  sender_name text not null,
  sender_phone text not null,
  recipient_name text not null,
  recipient_phone text not null,
  pickup_district_id bigint not null references public.cm_districts(id),
  pickup_address text not null,
  dropoff_district_id bigint not null references public.cm_districts(id),
  dropoff_address text not null,
  parcel_size text not null check (parcel_size in ('petit', 'moyen', 'volumineux')),
  parcel_description text,
  scheduled_at timestamptz,
  note text,
  payment_method text not null check (payment_method in ('especes_expediteur', 'especes_destinataire', 'momo_livreur')),
  mode text not null default 'auto' check (mode in ('auto', 'manuel')),
  tariff_id uuid,
  courier_id uuid references public.couriers(id) on delete set null,
  carrier_id uuid references public.carriers(id) on delete set null,
  price integer not null check (price > 0),
  status text not null default 'en_attente' check (status in ('en_attente', 'accepte', 'en_route', 'livre', 'annule')),
  respond_before timestamptz,
  tried uuid[] not null default '{}',
  consent_at timestamptz not null,
  cancel_reason text,
  cancelled_by text,
  created_at timestamptz not null default now(),
  accepted_at timestamptz,
  picked_at timestamptz,
  delivered_at timestamptz,
  cancelled_at timestamptz,
  updated_at timestamptz not null default now()
);
create index if not exists delivery_requests_sender on public.delivery_requests (sender_user_id, created_at desc);
create index if not exists delivery_requests_courier on public.delivery_requests (courier_id, status);
create index if not exists delivery_requests_carrier on public.delivery_requests (carrier_id, status);
create index if not exists delivery_requests_pending on public.delivery_requests (respond_before) where status = 'en_attente';
alter table public.delivery_requests enable row level security;
-- aucune politique : lecture et écriture uniquement par les fonctions ci-dessous (expéditeur = ses envois, livreur = ses courses, admin = tout)

create table if not exists public.delivery_request_events (
  id bigserial primary key,
  request_id uuid not null references public.delivery_requests(id) on delete cascade,
  status text not null,
  label text not null,
  at timestamptz not null default now()
);
create index if not exists delivery_request_events_req on public.delivery_request_events (request_id, at);
alter table public.delivery_request_events enable row level security;

create or replace function public.net_req_event(_req uuid, _status text, _label text)
returns void language sql security definer set search_path = public as $$
  insert into delivery_request_events (request_id, status, label) values (_req, _status, left(_label, 300));
$$;
revoke execute on function public.net_req_event(uuid, text, text) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 2. Offres pour un envoi (livreurs actifs qui couvrent le quartier de livraison)
-- ---------------------------------------------------------------------
create or replace function public.net_request_offers_raw(_pickup bigint, _dropoff bigint, _size text, _exclude uuid[] default '{}')
returns table (tariff_id uuid, courier_id uuid, carrier_id uuid, price int, covers_pickup boolean, name text, kind text, transport text, logo text, done bigint)
language sql stable security definer set search_path = public as $$
  select t.id, t.courier_id, t.carrier_id, public.net_effective_price(t.price, d.tariff_cap),
    exists (select 1 from delivery_tariffs p where p.district_id = _pickup and public.net_tariff_live(p)
            and ((t.courier_id is not null and p.courier_id = t.courier_id) or (t.carrier_id is not null and p.carrier_id = t.carrier_id))),
    coalesce(k.name, split_part(c.full_name, ' ', 1) || coalesce(' ' || left(nullif(split_part(c.full_name, ' ', 2), ''), 1) || '.', '')),
    case when t.courier_id is not null then 'independant' else 'entreprise' end,
    c.vehicle_type, coalesce(k.logo_url, c.photo_url),
    (select count(*) from deliveries x where x.status = 'delivered' and ((t.courier_id is not null and x.courier_id = t.courier_id) or (t.carrier_id is not null and x.carrier_id = t.carrier_id)))
      + (select count(*) from delivery_requests y where y.status = 'livre' and ((t.courier_id is not null and y.courier_id = t.courier_id) or (t.carrier_id is not null and y.carrier_id = t.carrier_id)))
  from delivery_tariffs t
  join cm_districts d on d.id = t.district_id
  left join couriers c on c.id = t.courier_id
  left join carriers k on k.id = t.carrier_id
  where t.district_id = _dropoff and public.net_tariff_live(t)
    and not (coalesce(t.courier_id, t.carrier_id) = any(coalesce(_exclude, '{}')))
    -- colis volumineux : ni vélo ni à pied
    and not (_size = 'volumineux' and t.courier_id is not null and c.vehicle_type in ('velo', 'pied'))
$$;
revoke execute on function public.net_request_offers_raw(bigint, bigint, text, uuid[]) from public, anon, authenticated;

create or replace function public.net_request_offers(_pickup bigint, _dropoff bigint, _size text default 'petit')
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  if not exists (select 1 from cm_districts where id = _pickup and is_active) or not exists (select 1 from cm_districts where id = _dropoff and is_active) then
    raise exception 'Choisissez les quartiers dans la liste.';
  end if;
  return jsonb_build_object(
    'offers', coalesce((select jsonb_agg(jsonb_build_object('id', o.tariff_id, 'price', o.price, 'name', o.name, 'kind', o.kind, 'transport', o.transport,
        'logo', o.logo, 'done', o.done, 'covers_pickup', o.covers_pickup) order by o.price, o.covers_pickup desc, o.done desc)
      from public.net_request_offers_raw(_pickup, _dropoff, coalesce(_size, 'petit')) o), '[]'::jsonb),
    'amachia_price', public.net_default_fee(_dropoff));
end $$;
grant execute on function public.net_request_offers(bigint, bigint, text) to anon, authenticated;

-- ---------------------------------------------------------------------
-- 3. Attribution : au livreur choisi, sinon au moins cher ; sans réponse en 10 min → suivant
-- ---------------------------------------------------------------------
create or replace function public.net_request_assign(_req uuid, _tariff uuid default null)
returns void language plpgsql security definer set search_path = public as $$
declare r delivery_requests; o record;
begin
  select * into r from delivery_requests where id = _req for update;
  if r.id is null or r.status <> 'en_attente' then return; end if;
  select * into o from public.net_request_offers_raw(r.pickup_district_id, r.dropoff_district_id, r.parcel_size, r.tried) x
    where _tariff is null or x.tariff_id = _tariff
    order by x.price, x.covers_pickup desc, x.done desc limit 1;
  if o.tariff_id is null then
    -- plus aucun livreur du réseau disponible : l'équipe Amachia attribue elle-même (prix inchangé)
    update delivery_requests set tariff_id = null, courier_id = null, carrier_id = null, respond_before = null, updated_at = now() where id = r.id;
    perform public.net_req_event(r.id, 'en_attente', 'Recherche d''un livreur par l''équipe Amachia');
    return;
  end if;
  update delivery_requests set tariff_id = o.tariff_id, courier_id = o.courier_id, carrier_id = o.carrier_id,
    respond_before = now() + interval '10 minutes', tried = tried || coalesce(o.courier_id, o.carrier_id), updated_at = now()
  where id = r.id;
  perform public.net_req_event(r.id, 'en_attente', 'Demande envoyée à ' || o.name);
end $$;
revoke execute on function public.net_request_assign(uuid, uuid) from public, anon, authenticated;

-- demandes sans réponse dans le délai : réattribution automatique (toutes les minutes)
create or replace function public.net_requests_tick()
returns int language plpgsql security definer set search_path = public as $$
declare r record; n int := 0;
begin
  for r in select id from delivery_requests where status = 'en_attente' and respond_before is not null and respond_before < now() for update skip locked loop
    perform public.net_req_event(r.id, 'en_attente', 'Pas de réponse du livreur : recherche du suivant');
    perform public.net_request_assign(r.id);
    n := n + 1;
  end loop;
  return n;
end $$;
revoke execute on function public.net_requests_tick() from public, anon, authenticated;

do $$ begin
  perform cron.unschedule('amachia-prime-requests-tick');
exception when others then null; end $$;
select cron.schedule('amachia-prime-requests-tick', '* * * * *', $$select public.net_requests_tick()$$);

-- ---------------------------------------------------------------------
-- 4. Expéditeur : créer, suivre, annuler
-- ---------------------------------------------------------------------
create or replace function public.net_request_create(_p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); sp text := public.net_phone9(_p->>'sender_phone'); rp text := public.net_phone9(_p->>'recipient_phone');
  pk cm_districts; dp cm_districts; sz text := coalesce(_p->>'parcel_size', 'petit'); sched timestamptz; code text; rid uuid; o record; tar uuid := nullif(_p->>'tariff_id', '')::uuid;
begin
  if uid is null then raise exception 'Confirmez d''abord votre adresse e-mail.'; end if;
  perform public.net_throttle('request_create', 10, interval '1 hour');
  if coalesce((_p->>'consent')::boolean, false) is not true then raise exception 'Vous devez accepter le traitement des données de l''envoi.'; end if;
  if length(btrim(coalesce(_p->>'sender_name', ''))) < 2 then raise exception 'Indiquez votre nom.'; end if;
  if sp !~ '^6\d{8}$' then raise exception 'Votre numéro de téléphone est invalide (9 chiffres, commence par 6).'; end if;
  if length(btrim(coalesce(_p->>'recipient_name', ''))) < 2 then raise exception 'Indiquez le nom du destinataire.'; end if;
  if rp !~ '^6\d{8}$' then raise exception 'Le numéro du destinataire est invalide (9 chiffres, commence par 6).'; end if;
  select * into pk from cm_districts where id = (_p->>'pickup_district_id')::bigint and is_active;
  select * into dp from cm_districts where id = (_p->>'dropoff_district_id')::bigint and is_active;
  if pk.id is null or dp.id is null then raise exception 'Choisissez les quartiers d''enlèvement et de livraison dans la liste.'; end if;
  if lower(pk.city) <> lower(dp.city) then raise exception 'L''enlèvement et la livraison doivent être dans la même ville.'; end if;
  if length(btrim(coalesce(_p->>'pickup_address', ''))) < 3 or length(btrim(coalesce(_p->>'dropoff_address', ''))) < 3 then raise exception 'Précisez les adresses (repère, rue, immeuble…).'; end if;
  if sz not in ('petit', 'moyen', 'volumineux') then raise exception 'Type de colis invalide.'; end if;
  if coalesce(_p->>'payment_method', '') not in ('especes_expediteur', 'especes_destinataire', 'momo_livreur') then raise exception 'Choisissez le mode de paiement.'; end if;
  if nullif(_p->>'scheduled_at', '') is not null then
    sched := (_p->>'scheduled_at')::timestamptz;
    if sched < now() + interval '30 minutes' then raise exception 'Une livraison programmée doit être prévue au moins 30 minutes à l''avance.'; end if;
    if sched > now() + interval '14 days' then raise exception 'Une livraison peut être programmée jusqu''à 14 jours à l''avance.'; end if;
  end if;
  -- prix calculé ici : offre choisie (si elle est toujours valable) ou la moins chère, sinon prix Amachia du quartier
  select * into o from public.net_request_offers_raw(pk.id, dp.id, sz) x where tar is null or x.tariff_id = tar order by x.price, x.covers_pickup desc, x.done desc limit 1;
  if tar is not null and o.tariff_id is null then raise exception 'Ce livreur n''est plus disponible : choisissez une autre offre.'; end if;
  loop
    code := 'AP-' || upper(substr(translate(encode(extensions.gen_random_bytes(6), 'base64'), '+/=0O1Il', ''), 1, 6));
    exit when length(code) = 9 and not exists (select 1 from delivery_requests where tracking_code = code);
  end loop;
  insert into delivery_requests (tracking_code, sender_user_id, sender_name, sender_phone, recipient_name, recipient_phone,
    pickup_district_id, pickup_address, dropoff_district_id, dropoff_address, parcel_size, parcel_description, scheduled_at, note,
    payment_method, mode, price, consent_at)
  values (code, uid, left(btrim(_p->>'sender_name'), 80), sp, left(btrim(_p->>'recipient_name'), 80), rp,
    pk.id, left(btrim(_p->>'pickup_address'), 300), dp.id, left(btrim(_p->>'dropoff_address'), 300), sz, nullif(left(btrim(coalesce(_p->>'parcel_description', '')), 200), ''),
    sched, nullif(left(btrim(coalesce(_p->>'note', '')), 300), ''), _p->>'payment_method', case when tar is null then 'auto' else 'manuel' end,
    coalesce(o.price, public.net_default_fee(dp.id)), now())
  returning id into rid;
  perform public.net_req_event(rid, 'en_attente', 'Demande créée');
  perform public.net_request_assign(rid, o.tariff_id);
  return jsonb_build_object('tracking_code', code, 'price', coalesce(o.price, public.net_default_fee(dp.id)));
end $$;

create or replace function public.net_request_json(r public.delivery_requests, _full boolean)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('tracking_code', r.tracking_code, 'status', r.status, 'price', r.price, 'parcel_size', r.parcel_size,
    'pickup_district', pk.name, 'dropoff_district', dp.name, 'city', dp.city, 'scheduled_at', r.scheduled_at, 'created_at', r.created_at,
    'accepted_at', r.accepted_at, 'picked_at', r.picked_at, 'delivered_at', r.delivered_at, 'cancelled_at', r.cancelled_at, 'cancel_reason', r.cancel_reason,
    'payment_method', r.payment_method, 'waiting_amachia', r.status = 'en_attente' and r.courier_id is null and r.carrier_id is null,
    'provider', case when r.status in ('accepte', 'en_route', 'livre') then jsonb_build_object(
        'name', coalesce(k.name, split_part(c.full_name, ' ', 1)), 'courier', case when r.carrier_id is not null then split_part(c.full_name, ' ', 1) end,
        'transport', c.vehicle_type, 'photo', coalesce(c.photo_url, k.logo_url),
        'phone', case when _full and r.status in ('accepte', 'en_route') then c.phone end) end,
    'events', (select jsonb_agg(jsonb_build_object('status', e.status, 'label', e.label, 'at', e.at) order by e.at) from delivery_request_events e where e.request_id = r.id))
    || case when _full then jsonb_build_object('sender_name', r.sender_name, 'recipient_name', r.recipient_name, 'recipient_phone', r.recipient_phone,
         'pickup_address', r.pickup_address, 'dropoff_address', r.dropoff_address, 'parcel_description', r.parcel_description, 'note', r.note) else '{}'::jsonb end
  from cm_districts pk
  join cm_districts dp on dp.id = r.dropoff_district_id
  left join couriers c on c.id = r.courier_id
  left join carriers k on k.id = r.carrier_id
  where pk.id = r.pickup_district_id
$$;
revoke execute on function public.net_request_json(public.delivery_requests, boolean) from public, anon, authenticated;

-- suivi public par code : état et étapes, sans adresse ni téléphone
create or replace function public.net_request_track(_code text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare r delivery_requests;
begin
  select * into r from delivery_requests where tracking_code = upper(btrim(coalesce(_code, '')));
  if r.id is null then return null; end if;
  return public.net_request_json(r, r.sender_user_id = auth.uid());
end $$;
grant execute on function public.net_request_track(text) to anon, authenticated;

create or replace function public.net_my_requests(_limit int default 50)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(public.net_request_json(r, true) order by r.created_at desc), '[]'::jsonb)
  from delivery_requests r where r.id in (select id from delivery_requests where sender_user_id = auth.uid() order by created_at desc limit least(greatest(coalesce(_limit, 50), 1), 200))
$$;
revoke execute on function public.net_my_requests(int) from public, anon;
grant execute on function public.net_my_requests(int) to authenticated;

create or replace function public.net_request_cancel(_code text, _reason text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r delivery_requests;
begin
  select * into r from delivery_requests where tracking_code = upper(btrim(_code)) and sender_user_id = auth.uid() for update;
  if r.id is null then raise exception 'Envoi introuvable.'; end if;
  if r.status not in ('en_attente', 'accepte') then raise exception 'Le livreur a déjà récupéré le colis : contactez-le ou contactez Amachia.'; end if;
  update delivery_requests set status = 'annule', cancelled_at = now(), cancelled_by = 'expediteur', cancel_reason = nullif(left(btrim(coalesce(_reason, '')), 200), ''), respond_before = null, updated_at = now() where id = r.id;
  perform public.net_req_event(r.id, 'annule', 'Envoi annulé par l''expéditeur');
  return public.net_request_track(r.tracking_code);
end $$;
revoke execute on function public.net_request_cancel(text, text) from public, anon;
grant execute on function public.net_request_cancel(text, text) to authenticated;

-- ---------------------------------------------------------------------
-- 5. Livreur / entreprise : demandes reçues, accepter / refuser, avancer
-- ---------------------------------------------------------------------
create or replace function public.net_requests_inbox()
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers := public.net_my_courier(); k carriers := public.net_my_carrier();
begin
  if c.id is null and k.id is null then raise exception 'Compte introuvable.'; end if;
  perform public.net_requests_tick();
  return coalesce((select jsonb_agg(public.net_request_json(r, true) || jsonb_build_object('id', r.id, 'respond_before', r.respond_before,
      'courier_id', r.courier_id, 'courier_name', (select full_name from couriers where id = r.courier_id), 'sender_phone', case when r.status in ('accepte', 'en_route') then r.sender_phone end,
      'recipient_phone', case when r.status in ('accepte', 'en_route') then r.recipient_phone end)
      order by (r.status = 'en_attente') desc, coalesce(r.scheduled_at, r.created_at))
    from delivery_requests r
    where ((c.id is not null and r.courier_id = c.id and r.carrier_id is null) or (k.id is not null and r.carrier_id = k.id))
      and (r.status in ('en_attente', 'accepte', 'en_route') or r.updated_at > now() - interval '3 days')), '[]'::jsonb);
end $$;

create or replace function public.net_request_respond(_id uuid, _accept boolean, _courier uuid default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers := public.net_my_courier(); k carriers := public.net_my_carrier(); r delivery_requests; who couriers;
begin
  select * into r from delivery_requests where id = _id for update;
  if r.id is null or not coalesce((c.id is not null and r.courier_id is not distinct from c.id and r.carrier_id is null) or (k.id is not null and r.carrier_id is not distinct from k.id), false) then
    raise exception 'Cette demande ne vous est pas destinée.';
  end if;
  if r.status <> 'en_attente' then raise exception 'Cette demande n''est plus en attente.'; end if;
  if not _accept then
    perform public.net_req_event(r.id, 'en_attente', 'Le livreur a décliné : recherche du suivant');
    update delivery_requests set respond_before = null where id = r.id;
    perform public.net_request_assign(r.id);
    return jsonb_build_object('ok', true);
  end if;
  if c.id is not null then
    if c.network_status <> 'actif' or c.status <> 'active' then raise exception 'Votre compte n''est pas actif.'; end if;
    who := c;
  else
    select * into who from couriers where id = _courier and carrier_id = k.id and status = 'active' and not company_disabled;
    if who.id is null then raise exception 'Choisissez un de vos livreurs actifs.'; end if;
  end if;
  update delivery_requests set status = 'accepte', courier_id = who.id, accepted_at = now(), respond_before = null, updated_at = now() where id = r.id;
  perform public.net_req_event(r.id, 'accepte', 'Course acceptée par ' || split_part(who.full_name, ' ', 1));
  return jsonb_build_object('ok', true, 'courier', who.full_name);
end $$;

create or replace function public.net_request_progress(_id uuid, _status text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers := public.net_my_courier(); k carriers := public.net_my_carrier(); r delivery_requests;
begin
  select * into r from delivery_requests where id = _id for update;
  if r.id is null or not coalesce((c.id is not null and r.courier_id is not distinct from c.id) or (k.id is not null and r.carrier_id is not distinct from k.id), false) then
    raise exception 'Cette course ne vous est pas attribuée.';
  end if;
  if _status = 'en_route' and r.status = 'accepte' then
    update delivery_requests set status = 'en_route', picked_at = now(), updated_at = now() where id = r.id;
    perform public.net_req_event(r.id, 'en_route', 'Colis récupéré, en route vers le destinataire');
  elsif _status = 'livre' and r.status = 'en_route' then
    update delivery_requests set status = 'livre', delivered_at = now(), updated_at = now() where id = r.id;
    perform public.net_req_event(r.id, 'livre', 'Colis remis au destinataire');
  else raise exception 'Étape invalide : la course doit d''abord être récupérée, puis livrée.'; end if;
  return jsonb_build_object('ok', true);
end $$;

revoke execute on function public.net_request_create(jsonb), public.net_requests_inbox(), public.net_request_respond(uuid, boolean, uuid), public.net_request_progress(uuid, text) from public, anon;
grant execute on function public.net_request_create(jsonb), public.net_requests_inbox(), public.net_request_respond(uuid, boolean, uuid), public.net_request_progress(uuid, text) to authenticated;

-- ---------------------------------------------------------------------
-- 6. Livreur indépendant → entreprise
-- ---------------------------------------------------------------------
create or replace function public.net_upgrade_to_company(_p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); c couriers := public.net_my_courier(); kid uuid; docs jsonb; mo text := public.net_phone9(coalesce(_p->>'momo_number', ''));
begin
  if c.id is null then raise exception 'Réservé aux livreurs indépendants.'; end if;
  if exists (select 1 from carriers where owner_user_id = uid) then raise exception 'Une demande de passage en entreprise existe déjà.'; end if;
  perform public.net_throttle('upgrade', 5, interval '1 hour');
  if coalesce((_p->>'consent')::boolean, false) is not true then raise exception 'Vous devez accepter le traitement des données de l''entreprise.'; end if;
  if length(btrim(coalesce(_p->>'company_name', ''))) < 2 then raise exception 'Indiquez le nom de l''entreprise.'; end if;
  if length(btrim(coalesce(_p->>'rccm_niu', ''))) < 5 then raise exception 'Indiquez le RCCM ou le NIU de l''entreprise.'; end if;
  if exists (select 1 from carriers where lower(btrim(name)) = lower(btrim(_p->>'company_name'))) then raise exception 'Une entreprise porte déjà ce nom sur Amachia Prime.'; end if;
  if mo <> '' and mo !~ '^6\d{8}$' then raise exception 'Numéro Mobile Money / Orange Money invalide.'; end if;
  -- documents de l'entreprise ; la CNI du responsable est celle déjà fournie par le livreur
  docs := public.net_check_docs(coalesce(_p->'docs', '{}'::jsonb), array['rccm', 'niu'], array['rccm', 'niu', 'patente', 'statuts', 'localisation'])
    || jsonb_strip_nulls(jsonb_build_object('manager_id_front', c.network_docs->>'id_front', 'manager_id_back', c.network_docs->>'id_back'));
  insert into carriers (name, logo_url, contact_name, phone, email, city, cities, is_active, owner_user_id, rccm_niu, manager_name, manager_first_name, manager_last_name,
    manager_birth_date, momo_number, momo_network, momo_name, network_status, consent_at, rccm_path, network_docs)
  values (left(btrim(_p->>'company_name'), 80), nullif(_p->>'logo_url', ''), c.full_name, c.phone, coalesce(c.email, (select email from auth.users where id = uid)), c.city,
    array[c.city], false, uid, upper(btrim(_p->>'rccm_niu')), c.full_name, c.first_name, c.last_name, c.birth_date,
    coalesce(nullif(mo, ''), c.momo_number), coalesce(nullif(_p->>'momo_network', ''), c.momo_network), coalesce(nullif(btrim(coalesce(_p->>'momo_name', '')), ''), c.momo_name),
    'en_attente', now(), docs->>'rccm', docs)
  returning id into kid;
  perform public.net_log('upgrade_request', 'carrier', kid);
  return public.net_me();
end $$;
revoke execute on function public.net_upgrade_to_company(jsonb) from public, anon;
grant execute on function public.net_upgrade_to_company(jsonb) to authenticated;

-- à la validation de l'entreprise : le livreur devient son 1er livreur, ses tarifs et courses passent à l'entreprise
create or replace function public.net_finish_upgrade(_carrier uuid)
returns void language plpgsql security definer set search_path = public as $$
declare k carriers; c couriers;
begin
  select * into k from carriers where id = _carrier;
  select * into c from couriers where user_id = k.owner_user_id and network_kind = 'independant';
  if k.id is null or c.id is null then return; end if;
  update couriers set carrier_id = k.id, network_kind = 'entreprise', network_status = 'actif', status = 'active' where id = c.id;
  -- tarifs : repris par l'entreprise (mêmes identifiants : les commandes en cours suivent)
  update delivery_tariffs t set carrier_id = k.id, courier_id = null, updated_at = now()
  where t.courier_id = c.id and not exists (select 1 from delivery_tariffs x where x.carrier_id = k.id and x.district_id = t.district_id);
  update delivery_tariffs set is_active = false, updated_at = now() where courier_id = c.id;
  update delivery_requests set carrier_id = k.id, updated_at = now() where courier_id = c.id and carrier_id is null and status in ('en_attente', 'accepte', 'en_route');
  perform public.net_log('upgrade_done', 'carrier', k.id);
end $$;
revoke execute on function public.net_finish_upgrade(uuid) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 7. Admin : envois à la demande
-- ---------------------------------------------------------------------
insert into public.admin_fn_sections (fn, sections) values
  ('admin_network_requests', array['livreurs']), ('admin_request_assign', array['livreurs']), ('admin_request_cancel', array['livreurs'])
on conflict (fn) do update set sections = excluded.sections;

create or replace function public.admin_network_requests(_status text default null, _limit int default 200)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_network_requests');
  perform public.net_requests_tick();
  return coalesce((select jsonb_agg(public.net_request_json(r, true) || jsonb_build_object('id', r.id, 'sender_phone', r.sender_phone, 'mode', r.mode,
      'respond_before', r.respond_before, 'tried', cardinality(r.tried), 'pickup_district_id', r.pickup_district_id, 'dropoff_district_id', r.dropoff_district_id,
      'assigned', coalesce((select name from carriers where id = r.carrier_id), (select full_name from couriers where id = r.courier_id))) order by r.created_at desc)
    from delivery_requests r where r.id in (select id from delivery_requests where _status is null or status = _status or (_status = 'sans_livreur' and status = 'en_attente' and courier_id is null and carrier_id is null)
          order by created_at desc limit least(greatest(coalesce(_limit, 200), 1), 500))), '[]'::jsonb);
end $$;

create or replace function public.admin_request_assign(_id uuid, _tariff uuid)
returns void language plpgsql security definer set search_path = public as $$
declare r delivery_requests;
begin
  perform public.admin_guard('admin_request_assign');
  select * into r from delivery_requests where id = _id for update;
  if r.id is null then raise exception 'Envoi introuvable.'; end if;
  if r.status not in ('en_attente', 'accepte') then raise exception 'Cet envoi ne peut plus être réattribué.'; end if;
  update delivery_requests set status = 'en_attente', accepted_at = null, tried = '{}', respond_before = null where id = r.id;
  perform public.net_req_event(r.id, 'en_attente', 'Réattribué par l''équipe Amachia');
  perform public.net_request_assign(r.id, _tariff);
  perform public.net_log('admin_request_assign', 'request', r.id, r.tracking_code);
end $$;

create or replace function public.admin_request_cancel(_id uuid, _reason text)
returns void language plpgsql security definer set search_path = public as $$
declare r delivery_requests;
begin
  perform public.admin_guard('admin_request_cancel');
  if length(btrim(coalesce(_reason, ''))) < 3 then raise exception 'Indiquez le motif de l''annulation.'; end if;
  select * into r from delivery_requests where id = _id for update;
  if r.id is null then raise exception 'Envoi introuvable.'; end if;
  if r.status in ('livre', 'annule') then raise exception 'Cet envoi est déjà terminé.'; end if;
  update delivery_requests set status = 'annule', cancelled_at = now(), cancelled_by = 'amachia', cancel_reason = left(btrim(_reason), 200), respond_before = null, updated_at = now() where id = r.id;
  perform public.net_req_event(r.id, 'annule', 'Envoi annulé par Amachia : ' || left(btrim(_reason), 150));
  perform public.net_log('admin_request_cancel', 'request', r.id, _reason);
end $$;

-- chiffres publics de la page d'accueil : envois compris
create or replace function public.net_public_stats()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'cities', (select count(distinct city) from cm_districts where is_active),
    'districts', (select count(*) from cm_districts where is_active),
    'deliveries', (select count(*) from deliveries where status = 'delivered') + (select count(*) from delivery_requests where status = 'livre'),
    'partners', (select count(*) from couriers where network_kind = 'independant' and network_status = 'actif')
              + (select count(*) from carriers where network_status = 'actif'),
    'covered', (select count(distinct t.district_id) from delivery_tariffs t where public.net_tariff_live(t))
  )
$$;

-- fonctions existantes étendues (tarifs admin par défaut, passage en entreprise, statistiques avec envois)
CREATE OR REPLACE FUNCTION public.net_stats(_courier uuid, _carrier uuid, _since timestamp with time zone)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with d as (
    select x.courier_pay, x.status, x.assigned_at, x.delivered_at, x.failed_at from deliveries x
    where (_courier is not null and x.courier_id = _courier) or (_carrier is not null and x.carrier_id = _carrier)
    union all
    -- courses « Commander un livreur » (expéditeurs)
    select r.price, case r.status when 'livre' then 'delivered' when 'en_route' then 'in_transit' else 'assigned' end, r.accepted_at, r.delivered_at, null::timestamptz
    from delivery_requests r
    where r.status in ('accepte', 'en_route', 'livre')
      and ((_courier is not null and r.courier_id = _courier) or (_carrier is not null and r.carrier_id = _carrier))
  )
  select jsonb_build_object(
    'today_total', (select count(*) from d where d.assigned_at::date = current_date or d.status in ('assigned', 'picked_up', 'in_transit')),
    'today_done', (select count(*) from d where d.status = 'delivered' and d.delivered_at::date = current_date),
    'today_earnings', (select coalesce(sum(d.courier_pay), 0) from d where d.status = 'delivered' and d.delivered_at::date = current_date),
    'in_progress', (select count(*) from d where d.status in ('assigned', 'picked_up', 'in_transit')),
    'period_done', (select count(*) from d where d.status = 'delivered' and d.delivered_at >= _since),
    'period_failed', (select count(*) from d where d.status = 'failed' and d.failed_at >= _since),
    'period_earnings', (select coalesce(sum(d.courier_pay), 0) from d where d.status = 'delivered' and d.delivered_at >= _since),
    'total_done', (select count(*) from d where d.status = 'delivered'),
    'total_failed', (select count(*) from d where d.status = 'failed'),
    'earned_total', (select coalesce(sum(d.courier_pay), 0) from d where d.status = 'delivered'),
    'avg_minutes', (select round(avg(extract(epoch from (d.delivered_at - d.assigned_at)) / 60)) from d where d.status = 'delivered' and d.delivered_at >= _since),
    'paid_total', (select coalesce(sum(p.amount), 0) from courier_payouts p
                   where (_courier is not null and p.courier_id = _courier) or (_carrier is not null and p.courier_id in (select id from couriers where carrier_id = _carrier)))
  )
$function$;

CREATE OR REPLACE FUNCTION public.net_register_independent(_p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare uid uuid := auth.uid(); ph text := public.net_phone9(_p->>'phone'); mo text := public.net_phone9(_p->>'momo_number');
  veh text := _p->>'transport'; ids bigint[]; cid uuid; d bigint; docs jsonb;
begin
  if uid is null then raise exception 'Connectez-vous d''abord (vérification de votre e-mail).'; end if;
  perform public.net_throttle('register', 5, interval '1 hour');
  if exists (select 1 from couriers where user_id = uid) or exists (select 1 from carriers where owner_user_id = uid) then
    raise exception 'Un compte Amachia Prime existe déjà pour cet e-mail.';
  end if;
  if coalesce((_p->>'consent')::boolean, false) is not true then raise exception 'Vous devez accepter le traitement de vos données personnelles.'; end if;
  if length(btrim(coalesce(_p->>'last_name', ''))) < 2 then raise exception 'Indiquez votre nom.'; end if;
  if length(btrim(coalesce(_p->>'first_name', ''))) < 2 then raise exception 'Indiquez votre prénom.'; end if;
  perform public.net_check_adult(_p->>'birth_date', 'Vous');
  if length(btrim(coalesce(_p->>'momo_name', ''))) < 3 then raise exception 'Indiquez le nom du titulaire du compte de paiement.'; end if;
  if ph !~ '^6\d{8}$' then raise exception 'Numéro de téléphone invalide (9 chiffres, commence par 6).'; end if;
  if mo !~ '^6\d{8}$' then raise exception 'Numéro Mobile Money / Orange Money invalide.'; end if;
  if coalesce(_p->>'momo_network', '') not in ('mtn', 'orange') then raise exception 'Choisissez MTN Mobile Money ou Orange Money.'; end if;
  if veh not in ('moto', 'voiture', 'velo', 'pied') then raise exception 'Choisissez votre moyen de transport.'; end if;
  if veh in ('moto', 'voiture') and length(btrim(coalesce(_p->>'vehicle_plate', ''))) < 4 then raise exception 'Indiquez l''immatriculation du véhicule.'; end if;
  docs := public.net_check_docs(coalesce(_p->'docs', '{}'::jsonb),
    array['id_front', 'id_back', 'selfie'] || case when veh in ('moto', 'voiture') then array['license_front', 'license_back'] else '{}'::text[] end,
    array['id_front', 'id_back', 'license_front', 'license_back', 'selfie']);
  if exists (select 1 from couriers where public.net_phone9(phone) = ph) then raise exception 'Ce numéro de téléphone est déjà utilisé par un livreur.'; end if;
  ids := public.net_check_districts(_p->>'city', array(select jsonb_array_elements_text(coalesce(_p->'districts', '[]'))::bigint));
  insert into couriers (first_name, last_name, birth_date, momo_name, full_name, phone, email, photo_url, city, districts, vehicle_type, vehicle_plate, status, availability, user_id,
    id_front_path, id_back_path, network_kind, network_status, momo_number, momo_network, consent_at, pay_per_delivery, network_docs)
  values (left(btrim(_p->>'first_name'), 60), upper(left(btrim(_p->>'last_name'), 60)), (_p->>'birth_date')::date, left(btrim(_p->>'momo_name'), 80),
    left(btrim(_p->>'first_name') || ' ' || upper(btrim(_p->>'last_name')), 80), ph, nullif(lower(btrim(coalesce(_p->>'email', ''))), ''), nullif(_p->>'photo_url', ''),
    btrim(_p->>'city'), array(select name from cm_districts where id = any(ids)), veh, nullif(upper(btrim(coalesce(_p->>'vehicle_plate', ''))), ''),
    'suspended', 'offline', uid, docs->>'id_front', docs->>'id_back', 'independant', 'en_attente', mo, _p->>'momo_network', now(), 0, docs)
  returning id into cid;
  foreach d in array ids loop
    insert into delivery_tariffs (courier_id, district_id, price) values (cid, d, public.net_default_fee(d)) on conflict do nothing;
  end loop;
  perform public.net_log('register_independent', 'courier', cid);
  return jsonb_build_object('ok', true, 'kind', 'independant');
end $function$;

CREATE OR REPLACE FUNCTION public.net_register_company(_p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare uid uuid := auth.uid(); ph text := public.net_phone9(_p->>'phone'); mo text := public.net_phone9(_p->>'momo_number');
  ids bigint[]; kid uuid; d bigint; docs jsonb; em text := lower(btrim(coalesce(_p->>'email', '')));
begin
  if uid is null then raise exception 'Connectez-vous d''abord (vérification de votre e-mail).'; end if;
  perform public.net_throttle('register', 5, interval '1 hour');
  if exists (select 1 from couriers where user_id = uid) or exists (select 1 from carriers where owner_user_id = uid) then
    raise exception 'Un compte Amachia Prime existe déjà pour cet e-mail.';
  end if;
  if coalesce((_p->>'consent')::boolean, false) is not true then raise exception 'Vous devez accepter le traitement des données personnelles.'; end if;
  if length(btrim(coalesce(_p->>'company_name', ''))) < 2 then raise exception 'Indiquez le nom de l''entreprise.'; end if;
  if length(btrim(coalesce(_p->>'rccm_niu', ''))) < 5 then raise exception 'Indiquez le RCCM ou le NIU de l''entreprise.'; end if;
  if length(btrim(coalesce(_p->>'manager_last_name', ''))) < 2 then raise exception 'Indiquez le nom du responsable.'; end if;
  if length(btrim(coalesce(_p->>'manager_first_name', ''))) < 2 then raise exception 'Indiquez le prénom du responsable.'; end if;
  perform public.net_check_adult(_p->>'manager_birth_date', 'Le responsable');
  if length(btrim(coalesce(_p->>'momo_name', ''))) < 3 then raise exception 'Indiquez le nom du titulaire du compte de paiement.'; end if;
  if ph !~ '^6\d{8}$' then raise exception 'Numéro de téléphone invalide (9 chiffres, commence par 6).'; end if;
  if em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Adresse e-mail invalide.'; end if;
  if mo !~ '^6\d{8}$' then raise exception 'Numéro Mobile Money / Orange Money invalide.'; end if;
  if coalesce(_p->>'momo_network', '') not in ('mtn', 'orange') then raise exception 'Choisissez MTN Mobile Money ou Orange Money.'; end if;
  docs := public.net_check_docs(coalesce(_p->'docs', '{}'::jsonb),
    array['rccm', 'niu', 'manager_id_front', 'manager_id_back'],
    array['rccm', 'niu', 'manager_id_front', 'manager_id_back', 'patente', 'statuts', 'localisation']);
  if exists (select 1 from carriers where lower(btrim(name)) = lower(btrim(_p->>'company_name'))) then raise exception 'Une entreprise porte déjà ce nom sur Amachia Prime.'; end if;
  ids := public.net_check_districts(_p->>'city', array(select jsonb_array_elements_text(coalesce(_p->'districts', '[]'))::bigint));
  insert into carriers (manager_first_name, manager_last_name, manager_birth_date, momo_name, name, logo_url, contact_name, phone, email, city, cities, is_active, owner_user_id, rccm_niu, manager_name,
    momo_number, momo_network, network_status, consent_at, rccm_path, network_docs)
  values (left(btrim(_p->>'manager_first_name'), 60), upper(left(btrim(_p->>'manager_last_name'), 60)), (_p->>'manager_birth_date')::date, left(btrim(_p->>'momo_name'), 80),
    left(btrim(_p->>'company_name'), 80), nullif(_p->>'logo_url', ''), left(btrim(_p->>'manager_first_name') || ' ' || upper(btrim(_p->>'manager_last_name')), 80), ph, em, btrim(_p->>'city'),
    array[btrim(_p->>'city')], false, uid, upper(btrim(_p->>'rccm_niu')), left(btrim(_p->>'manager_first_name') || ' ' || upper(btrim(_p->>'manager_last_name')), 80), mo, _p->>'momo_network', 'en_attente', now(),
    docs->>'rccm', docs)
  returning id into kid;
  foreach d in array ids loop
    insert into delivery_tariffs (carrier_id, district_id, price) values (kid, d, public.net_default_fee(d)) on conflict do nothing;
  end loop;
  perform public.net_log('register_company', 'carrier', kid);
  return jsonb_build_object('ok', true, 'kind', 'entreprise');
end $function$;

CREATE OR REPLACE FUNCTION public.net_set_tariff(_district bigint, _price integer, _active boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare c couriers := public.net_my_courier(); k carriers := public.net_my_carrier(); d cm_districts; t delivery_tariffs;
begin
  if c.id is null and k.id is null then raise exception 'Compte introuvable.'; end if;
  perform public.net_throttle('tariff', 300, interval '10 minutes');
  select * into d from cm_districts where id = _district and is_active;
  if d.id is null then raise exception 'Quartier inconnu : choisissez-le dans la liste.'; end if;
  if _price is not null and (_price < 100 or _price > 100000) then raise exception 'Le tarif doit être compris entre 100 et 100 000 FCFA.'; end if;
  if _price is not null and _price % 25 <> 0 then raise exception 'Le tarif doit être un multiple de 25 FCFA.'; end if;
  if c.id is not null then
    insert into delivery_tariffs (courier_id, district_id, price, is_active) values (c.id, d.id, coalesce(_price, public.net_default_fee(d.id)), coalesce(_active, true))
    on conflict (courier_id, district_id) where courier_id is not null do update set price = excluded.price, is_active = excluded.is_active, updated_at = now()
    returning * into t;
  else
    insert into delivery_tariffs (carrier_id, district_id, price, is_active) values (k.id, d.id, coalesce(_price, public.net_default_fee(d.id)), coalesce(_active, true))
    on conflict (carrier_id, district_id) where carrier_id is not null do update set price = excluded.price, is_active = excluded.is_active, updated_at = now()
    returning * into t;
  end if;
  return jsonb_build_object('id', t.id, 'price', t.price, 'effective_price', public.net_effective_price(t.price, d.tariff_cap), 'cap', d.tariff_cap);
end $function$;

CREATE OR REPLACE FUNCTION public.net_tariffs()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare c couriers := public.net_my_courier(); k carriers := public.net_my_carrier();
begin
  if c.id is null and k.id is null then raise exception 'Compte introuvable.'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'district_id', d.id, 'district', d.name, 'city', d.city, 'price', t.price, 'admin_price', public.net_default_fee(d.id),
      'effective_price', public.net_effective_price(t.price, d.tariff_cap), 'cap', d.tariff_cap, 'is_active', t.is_active,
      'admin_suspended', t.admin_suspended, 'admin_note', t.admin_note, 'live', public.net_tariff_live(t), 'updated_at', t.updated_at,
      'competitors', (select count(*) from delivery_tariffs o where o.district_id = t.district_id and o.id <> t.id and public.net_tariff_live(o)),
      'best_price', (select min(public.net_effective_price(o.price, d.tariff_cap)) from delivery_tariffs o where o.district_id = t.district_id and o.id <> t.id and public.net_tariff_live(o)))
    order by d.city, d.name)
    from delivery_tariffs t join cm_districts d on d.id = t.district_id
    where (c.id is not null and t.courier_id = c.id) or (k.id is not null and t.carrier_id = k.id)), '[]'::jsonb);
end $function$;

CREATE OR REPLACE FUNCTION public.net_me()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare c couriers := public.net_my_courier(); k carriers := public.net_my_carrier(); since timestamptz := date_trunc('month', now());
begin
  if auth.uid() is null then return null; end if;
  if c.id is not null then
    return jsonb_build_object('kind', 'independant', 'status', c.network_status, 'review_note', c.review_note,
      'profile', jsonb_build_object('id', c.id, 'full_name', c.full_name, 'phone', c.phone, 'email', c.email, 'photo_url', c.photo_url, 'city', c.city,
        'transport', c.vehicle_type, 'vehicle_plate', c.vehicle_plate, 'momo_number', c.momo_number, 'momo_network', c.momo_network, 'momo_name', c.momo_name, 'birth_date', c.birth_date, 'first_name', c.first_name, 'last_name', c.last_name,
        'available', c.availability <> 'offline', 'courier_code', c.courier_code, 'has_id', c.id_front_path is not null, 'created_at', c.created_at),
      'stats', public.net_stats(c.id, null, since),
      'upgrade', case when k.id is not null then jsonb_build_object('company_name', k.name, 'status', k.network_status, 'review_note', k.review_note, 'created_at', k.created_at) end);
  elsif k.id is not null then
    return jsonb_build_object('kind', 'entreprise', 'status', k.network_status, 'review_note', k.review_note,
      'profile', jsonb_build_object('id', k.id, 'company_name', k.name, 'rccm_niu', k.rccm_niu, 'manager_name', k.manager_name, 'phone', k.phone,
        'email', k.email, 'city', k.city, 'logo_url', k.logo_url, 'momo_number', k.momo_number, 'momo_network', k.momo_network, 'momo_name', k.momo_name, 'created_at', k.created_at,
        'couriers', (select count(*) from couriers where carrier_id = k.id), 'couriers_active', (select count(*) from couriers where carrier_id = k.id and status = 'active' and not company_disabled)),
      'stats', public.net_stats(null, k.id, since));
  end if;
  return jsonb_build_object('kind', null);
end $function$;

CREATE OR REPLACE FUNCTION public.admin_network_review(_kind text, _id uuid, _decision text, _note text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  perform public.admin_guard('admin_network_review');
  if _decision not in ('actif', 'suspendu', 'refuse') then raise exception 'Décision invalide.'; end if;
  if _decision = 'refuse' and length(btrim(coalesce(_note, ''))) < 3 then raise exception 'Indiquez le motif du refus.'; end if;
  if _kind = 'independant' then
    update couriers set network_status = _decision, review_note = nullif(btrim(coalesce(_note, '')), ''), reviewed_at = now(),
      status = case when _decision = 'actif' then 'active' else 'suspended' end,
      code_verified_at = case when _decision = 'actif' then coalesce(code_verified_at, now()) else code_verified_at end,
      availability = case when _decision = 'actif' then availability else 'offline' end
    where id = _id and network_kind = 'independant';
  elsif _kind = 'entreprise' then
    update carriers set network_status = _decision, review_note = nullif(btrim(coalesce(_note, '')), ''), reviewed_at = now(),
      is_active = (_decision = 'actif'), updated_at = now()
    where id = _id and network_status is not null;
    -- entreprise suspendue : ses livreurs ne reçoivent plus de courses
    if _decision <> 'actif' then update couriers set availability = 'offline' where carrier_id = _id; end if;
    if found and _decision = 'actif' then perform public.net_finish_upgrade(_id); end if;
  else raise exception 'Type de compte invalide.'; end if;
  if not found then raise exception 'Compte introuvable.'; end if;
  perform public.net_log('admin_review_' || _decision, _kind, _id, _note);
  insert into admin_activity (user_id, kind, target, label) values (auth.uid(), 'action', '/admin/reseau-livraison',
    'Réseau de livraison : compte ' || _kind || ' → ' || _decision);
end $function$;