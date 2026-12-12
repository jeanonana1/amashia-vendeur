-- MODÈLE ÉCONOMIQUE — Étape 4 : crédit façon Yango pour les livreurs EXTERNES (indépendants : compte personnel ;
-- entreprises : un seul compte pour toute l'équipe). Recharge MTN / Orange (SasPay). À chaque course livrée, la commission
-- (10 %) — et, en espèces, les frais de service (5 %) — sont prélevés. Pas assez de crédit = pas de nouvelle course.
-- Les internes (salariés) n'ont ni crédit ni commission. Additif : rien n'est supprimé.

create table if not exists public.credit_accounts (
  id uuid primary key default gen_random_uuid(),
  courier_id uuid unique references public.couriers(id),
  carrier_id uuid unique references public.carriers(id),
  balance int not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check ((courier_id is null) <> (carrier_id is null))
);
create table if not exists public.credit_transactions (
  id bigserial primary key,
  account_id uuid not null references public.credit_accounts(id),
  kind text not null check (kind in ('recharge', 'commission', 'frais_service', 'bienvenue', 'ajustement')),
  amount int not null,
  balance_after int not null,
  request_id uuid, order_id uuid, intent_id uuid, courier_id uuid,
  note text, created_by uuid,
  created_at timestamptz not null default now()
);
create unique index if not exists credit_tx_request_uniq on public.credit_transactions (request_id, kind) where request_id is not null;
create unique index if not exists credit_tx_order_uniq on public.credit_transactions (order_id, kind) where order_id is not null;
create unique index if not exists credit_tx_intent_uniq on public.credit_transactions (intent_id) where intent_id is not null;
create index if not exists credit_tx_account_idx on public.credit_transactions (account_id, created_at desc);
alter table public.credit_accounts enable row level security;
alter table public.credit_transactions enable row level security;

alter table public.payment_intents add column if not exists credit_account_id uuid references public.credit_accounts(id);
alter table public.payment_intents drop constraint if exists payment_intents_kind_check;
alter table public.payment_intents add constraint payment_intents_kind_check check (kind = any (array['full', 'delivery', 'prime', 'credit']));
alter table public.courier_feed drop constraint if exists courier_feed_kind_check;
alter table public.courier_feed add constraint courier_feed_kind_check check (kind = any (array['new_order', 'assigned', 'taken', 'cancelled', 'contact', 'status', 'credit']));

-- Mouvement de crédit (verrou sur le compte, idempotent par course / commande / paiement)
create or replace function public.credit_tx(_acc uuid, _kind text, _amount int, _request uuid default null, _order uuid default null,
  _intent uuid default null, _courier uuid default null, _note text default null)
returns int language plpgsql security definer set search_path = public as $$
declare b int;
begin
  perform 1 from credit_accounts where id = _acc for update;
  if (_request is not null and exists (select 1 from credit_transactions where request_id = _request and kind = _kind))
     or (_order is not null and exists (select 1 from credit_transactions where order_id = _order and kind = _kind))
     or (_intent is not null and exists (select 1 from credit_transactions where intent_id = _intent)) then
    select balance into b from credit_accounts where id = _acc; return b;
  end if;
  update credit_accounts set balance = balance + _amount, updated_at = now() where id = _acc returning balance into b;
  insert into credit_transactions (account_id, kind, amount, balance_after, request_id, order_id, intent_id, courier_id, note, created_by)
  values (_acc, _kind, _amount, b, _request, _order, _intent, _courier, left(_note, 300), auth.uid());
  return b;
end $$;
revoke all on function public.credit_tx(uuid, text, int, uuid, uuid, uuid, uuid, text) from public, anon, authenticated;

-- Compte crédit d'un livreur externe (créé au besoin avec le crédit de bienvenue) ; null pour un interne
create or replace function public.credit_account_of(c couriers)
returns uuid language plpgsql security definer set search_path = public as $$
declare a uuid; w int;
begin
  if c.id is null or coalesce(c.driver_type, 'externe') = 'interne' then return null; end if;
  if c.network_kind = 'entreprise' and c.carrier_id is not null then
    select id into a from credit_accounts where carrier_id = c.carrier_id;
    if a is null then insert into credit_accounts (carrier_id) values (c.carrier_id) on conflict (carrier_id) do nothing returning id into a;
      if a is null then select id into a from credit_accounts where carrier_id = c.carrier_id;
      else select credit_welcome into w from prime_pricing where id = 1; if w > 0 then perform credit_tx(a, 'bienvenue', w, null, null, null, null, 'Crédit de bienvenue Amachia Prime'); end if; end if;
    end if;
  else
    select id into a from credit_accounts where courier_id = c.id;
    if a is null then insert into credit_accounts (courier_id) values (c.id) on conflict (courier_id) do nothing returning id into a;
      if a is null then select id into a from credit_accounts where courier_id = c.id;
      else select credit_welcome into w from prime_pricing where id = 1; if w > 0 then perform credit_tx(a, 'bienvenue', w, null, null, null, null, 'Crédit de bienvenue Amachia Prime'); end if; end if;
    end if;
  end if;
  return a;
end $$;
revoke all on function public.credit_account_of(couriers) from public, anon, authenticated;

-- Montant prélevé pour une course Prime : commission (+ frais de service si le livreur encaisse le client)
create or replace function public.credit_need_request(r delivery_requests)
returns int language sql stable security definer set search_path = public as $$
  select coalesce(r.commission, round(coalesce(r.price, 0) * p.commission_pct / (100 + p.service_fee_pct))::int, 0)
       + case when p.cash_service_from_credit and coalesce(r.payment_method, '') in ('especes_destinataire', 'especes_expediteur', 'momo_livreur')
              then coalesce(r.service_fee, 0) else 0 end
  from prime_pricing p where p.id = 1
$$;

-- Crédit réservé par les courses en cours (pas encore prélevées) des livreurs de ce compte
create or replace function public.credit_pending(_acc uuid)
returns int language sql stable security definer set search_path = public as $$
  select coalesce(sum(public.credit_need_request(r)), 0)::int
  from delivery_requests r join couriers c on c.id = r.courier_id
  join credit_accounts a on a.id = _acc and ((a.courier_id is not null and a.courier_id = c.id) or (a.carrier_id is not null and a.carrier_id = c.carrier_id and c.network_kind = 'entreprise'))
  where r.status in ('accepte', 'en_route')
    and not exists (select 1 from credit_transactions t where t.request_id = r.id and t.kind = 'commission')
$$;

-- Le livreur peut-il prendre une course demandant _need de crédit et pesant _kg ? (null = oui, sinon la raison)
create or replace function public.courier_take_block(c couriers, _need int, _kg numeric)
returns text language plpgsql security definer set search_path = public as $$
declare a uuid; bal int; load numeric; p prime_pricing;
begin
  select * into p from prime_pricing where id = 1;
  select coalesce(sum(r.weight_kg), 0) into load from delivery_requests r where r.courier_id = c.id and r.status in ('accepte', 'en_route');
  if load + coalesce(_kg, 0) > p.max_load_kg then
    return format('Charge maximum atteinte : vous transportez déjà %s kg (maximum %s kg). Livrez vos colis avant d''en prendre un autre.', load, p.max_load_kg);
  end if;
  a := public.credit_account_of(c);
  if a is null then return null; end if;
  select balance into bal from credit_accounts where id = a;
  if bal - public.credit_pending(a) < greatest(coalesce(_need, 0), 1) then
    return 'Vous n''avez plus de crédit. Vous ne pouvez plus recevoir de commandes. Rechargez votre compte pour continuer.';
  end if;
  return null;
end $$;
revoke all on function public.courier_take_block(couriers, int, numeric) from public, anon, authenticated;

-- Prélèvement automatique quand une course Prime est livrée + alerte de solde bas (répétée tant que le solde baisse)
create or replace function public.credit_on_request_delivered() returns trigger language plpgsql security definer set search_path = public as $$
declare c couriers; a uuid; p prime_pricing; b int; com int; fee int; k carriers;
begin
  if new.status <> 'livre' or old.status = 'livre' or new.courier_id is null then return new; end if;
  select * into c from couriers where id = new.courier_id;
  a := public.credit_account_of(c);
  if a is null then return new; end if;
  select * into p from prime_pricing where id = 1;
  com := coalesce(new.commission, round(coalesce(new.price, 0) * p.commission_pct / (100 + p.service_fee_pct))::int, 0);
  fee := case when p.cash_service_from_credit and coalesce(new.payment_method, '') in ('especes_destinataire', 'especes_expediteur', 'momo_livreur') then coalesce(new.service_fee, 0) else 0 end;
  b := public.credit_tx(a, 'commission', -com, new.id, null, null, c.id, 'Commission Amachia · course ' || new.tracking_code);
  if fee > 0 then b := public.credit_tx(a, 'frais_service', -fee, new.id, null, null, c.id, 'Frais de service encaissés · course ' || new.tracking_code); end if;
  if b < p.credit_low_alert then
    insert into courier_feed (kind, courier_id, info)
    select 'credit', x.id, jsonb_build_object('balance', b, 'threshold', p.credit_low_alert, 'blocked', b <= 0)
    from couriers x where (x.id = c.id) or (c.network_kind = 'entreprise' and x.carrier_id = c.carrier_id and x.status = 'active');
  end if;
  return new;
exception when others then
  raise warning 'credit_on_request_delivered: %', sqlerrm;
  return new;
end $$;
drop trigger if exists credit_on_request_delivered on public.delivery_requests;
create trigger credit_on_request_delivered after update of status on public.delivery_requests for each row execute function public.credit_on_request_delivered();

-- Paiement SasPay confirmé : le crédit est ajouté une seule fois
create or replace function public.credit_apply_paid(_intent uuid)
returns void language plpgsql security definer set search_path = public as $$
declare i payment_intents;
begin
  select * into i from payment_intents where id = _intent for update;
  if i.id is null or i.kind <> 'credit' or i.status <> 'paid' or i.credit_account_id is null then return; end if;
  perform public.credit_tx(i.credit_account_id, 'recharge', i.amount, null, null, i.id, null, 'Recharge ' || case i.network when 'mtn_cm' then 'MTN Mobile Money' else 'Orange Money' end);
  update payment_intents set status = 'consumed', consumed_at = now() where id = i.id;
end $$;
revoke all on function public.credit_apply_paid(uuid) from public, anon, authenticated;

create or replace function public.payment_server_update(_secret text, _id uuid, _patch jsonb)
 returns jsonb language plpgsql security definer set search_path to 'public' as $function$
declare i payment_intents; st text := nullif(_patch ->> 'status', '');
begin
  if not payment_server_ok(_secret) then raise exception 'Accès refusé.' using errcode = '42501'; end if;
  select * into i from payment_intents where id = _id for update;
  if i.id is null then raise exception 'Paiement introuvable.'; end if;
  if i.status in ('paid', 'consumed', 'refunded') and st in ('created', 'pending', 'failed') then st := null; end if;
  if st is not null and st not in ('pending', 'paid', 'failed') then raise exception 'Statut invalide.'; end if;
  update payment_intents set
    provider_payment_id = coalesce(provider_payment_id, nullif(_patch ->> 'provider_payment_id', '')),
    provider_reference = coalesce(nullif(_patch ->> 'provider_reference', ''), provider_reference),
    checkout_url = coalesce(nullif(_patch ->> 'checkout_url', ''), checkout_url),
    provider_note = coalesce(nullif(left(_patch ->> 'provider_note', 400), ''), provider_note),
    status = case when status = 'consumed' then status else coalesce(st, status) end,
    charged = coalesce(nullif(_patch ->> 'charged', '')::numeric::int, charged),
    net_amount = coalesce(nullif(_patch ->> 'net_amount', '')::numeric::int, net_amount),
    fee = coalesce(nullif(_patch ->> 'fee', '')::numeric::int, fee),
    failure_reason = case when st = 'failed' then left(coalesce(nullif(_patch ->> 'failure_reason', ''), nullif(_patch ->> 'provider_note', ''), 'Paiement refusé ou annulé'), 300) else failure_reason end,
    paid_at = case when st = 'paid' and paid_at is null then now() else paid_at end,
    updated_at = now()
  where id = _id returning * into i;
  if i.kind = 'prime' and i.status = 'paid' then perform prime_activate_paid(i.id); select * into i from payment_intents where id = _id; end if;
  if i.kind = 'credit' and i.status = 'paid' then perform credit_apply_paid(i.id); select * into i from payment_intents where id = _id; end if;
  return jsonb_build_object('id', i.id, 'status', i.status);
end $function$;

-- Compte crédit de la personne connectée : livreur (application) ou responsable d'entreprise / indépendant (site Prime)
create or replace function public.credit_my_account()
returns uuid language plpgsql security definer set search_path = public as $$
declare c couriers := public.current_courier(); k carriers := public.net_my_carrier(); n couriers;
begin
  if c.id is not null then return public.credit_account_of(c); end if;
  if k.id is not null then
    select * into n from couriers where carrier_id = k.id and network_kind = 'entreprise' limit 1;
    if n.id is not null then return public.credit_account_of(n); end if;
    insert into credit_accounts (carrier_id) values (k.id) on conflict (carrier_id) do nothing;
    return (select id from credit_accounts where carrier_id = k.id);
  end if;
  n := public.net_my_courier();
  if n.id is not null then return public.credit_account_of(n); end if;
  return null;
end $$;
revoke all on function public.credit_my_account() from public, anon;

create or replace function public.credit_summary(_acc uuid, _limit int default 100)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('account_id', a.id, 'balance', a.balance, 'pending', public.credit_pending(a.id),
    'available', a.balance - public.credit_pending(a.id), 'company', (select name from carriers where id = a.carrier_id),
    'low_alert', p.credit_low_alert, 'min_topup', p.credit_min_topup, 'commission_pct', p.commission_pct, 'service_fee_pct', p.service_fee_pct,
    'cash_service_from_credit', p.cash_service_from_credit,
    'history', coalesce((select jsonb_agg(jsonb_build_object('id', t.id, 'kind', t.kind, 'amount', t.amount, 'balance_after', t.balance_after, 'note', t.note, 'at', t.created_at,
        'courier', (select split_part(full_name, ' ', 1) from couriers where id = t.courier_id)) order by t.created_at desc)
      from (select * from credit_transactions where account_id = a.id order by created_at desc limit greatest(1, least(_limit, 500))) t), '[]'::jsonb),
    'topups', coalesce((select jsonb_agg(jsonb_build_object('id', i.id, 'amount', i.amount, 'status', i.status, 'network', i.network, 'at', i.created_at, 'reason', i.failure_reason) order by i.created_at desc)
      from (select * from payment_intents where credit_account_id = a.id order by created_at desc limit 10) i), '[]'::jsonb))
  from credit_accounts a, prime_pricing p where a.id = _acc and p.id = 1
$$;
revoke all on function public.credit_summary(uuid, int) from public, anon, authenticated;

create or replace function public.credit_me()
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers := public.current_courier(); a uuid;
begin
  if c.id is not null and coalesce(c.driver_type, 'externe') = 'interne' then
    return jsonb_build_object('internal', true);
  end if;
  a := public.credit_my_account();
  if a is null then return jsonb_build_object('internal', false, 'none', true); end if;
  return public.credit_summary(a) || jsonb_build_object('internal', false);
end $$;
revoke all on function public.credit_me() from public, anon;
grant execute on function public.credit_me() to authenticated;

-- Demande de recharge (le montant est contrôlé ici ; le paiement est poussé ensuite par le serveur SasPay)
create or replace function public.credit_topup_create(_amount int, _network text, _phone text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare a uuid := public.credit_my_account(); p prime_pricing; ph text; iid uuid; recent int; who text;
begin
  if a is null then raise exception 'Le crédit concerne uniquement les livreurs externes et les entreprises de livraison.'; end if;
  select * into p from prime_pricing where id = 1;
  if coalesce(_amount, 0) < p.credit_min_topup then raise exception 'Recharge minimum : % FCFA.', p.credit_min_topup; end if;
  if _amount > 500000 then raise exception 'Recharge maximum : 500 000 FCFA par paiement.'; end if;
  if _network not in ('mtn_cm', 'orange_cm') then raise exception 'Choisissez MTN Mobile Money ou Orange Money.'; end if;
  ph := right(regexp_replace(coalesce(_phone, ''), '\D', '', 'g'), 9);
  if ph !~ '^6\d{8}$' then raise exception 'Numéro de paiement invalide : 9 chiffres commençant par 6.'; end if;
  select count(*) into recent from payment_intents where kind = 'credit' and credit_account_id = a and created_at > now() - interval '1 hour';
  if recent >= 8 then raise exception 'Trop de tentatives de recharge : réessayez dans une heure.'; end if;
  select coalesce((select name from carriers k join credit_accounts x on x.carrier_id = k.id where x.id = a), (select full_name from couriers k join credit_accounts x on x.courier_id = k.id where x.id = a)) into who;
  insert into payment_intents (user_id, customer_name, request_key, kind, amount, network, payer_phone, quote, credit_account_id)
  values (auth.uid(), left(coalesce(who, 'Livreur Amachia Prime'), 150), gen_random_uuid(), 'credit', _amount, _network, ph, jsonb_build_object('credit', _amount), a)
  returning id into iid;
  return jsonb_build_object('id', iid, 'amount', _amount);
end $$;
revoke all on function public.credit_topup_create(int, text, text) from public, anon;
grant execute on function public.credit_topup_create(int, text, text) to authenticated;

create or replace function public.credit_topup_status(_id uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('id', i.id, 'status', i.status, 'amount', i.amount, 'reason', i.failure_reason)
  from payment_intents i where i.id = _id and i.kind = 'credit' and i.credit_account_id = public.credit_my_account()
$$;
revoke all on function public.credit_topup_status(uuid) from public, anon;
grant execute on function public.credit_topup_status(uuid) to authenticated;

-- Admin : comptes, historique, ajustement manuel (enregistré au journal)
create or replace function public.admin_credit_accounts()
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_credit_accounts');
  return jsonb_build_object('settings', (select jsonb_build_object('low_alert', credit_low_alert, 'welcome', credit_welcome, 'commission_pct', commission_pct) from prime_pricing where id = 1),
    'accounts', coalesce((select jsonb_agg(x order by (x->>'balance')::int) from (
      select jsonb_build_object('id', a.id, 'balance', a.balance, 'pending', public.credit_pending(a.id),
        'owner', coalesce(k.name, c.full_name), 'type', case when a.carrier_id is not null then 'entreprise' else 'indépendant' end,
        'code', c.courier_code, 'phone', coalesce(k.phone, c.phone), 'updated_at', a.updated_at,
        'couriers', case when a.carrier_id is not null then (select count(*) from couriers z where z.carrier_id = a.carrier_id) else 1 end,
        'commissions_30d', -coalesce((select sum(amount) from credit_transactions t where t.account_id = a.id and t.kind in ('commission', 'frais_service') and t.created_at > now() - interval '30 days'), 0),
        'recharges_30d', coalesce((select sum(amount) from credit_transactions t where t.account_id = a.id and t.kind = 'recharge' and t.created_at > now() - interval '30 days'), 0)) x
      from credit_accounts a left join carriers k on k.id = a.carrier_id left join couriers c on c.id = a.courier_id) s), '[]'::jsonb));
end $$;
create or replace function public.admin_credit_history(_acc uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_credit_history');
  return public.credit_summary(_acc, 300);
end $$;
create or replace function public.admin_credit_adjust(_acc uuid, _amount int, _note text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare b int;
begin
  perform public.admin_guard('admin_credit_adjust');
  if coalesce(_amount, 0) = 0 or abs(_amount) > 1000000 then raise exception 'Montant invalide.'; end if;
  if length(btrim(coalesce(_note, ''))) < 5 then raise exception 'Indiquez la raison de l''ajustement.'; end if;
  if not exists (select 1 from credit_accounts where id = _acc) then raise exception 'Compte introuvable.'; end if;
  b := public.credit_tx(_acc, 'ajustement', _amount, null, null, null, null, btrim(_note));
  perform public.net_log('credit_adjust', 'credit', _acc, _amount::text || ' : ' || left(_note, 150));
  return jsonb_build_object('balance', b);
end $$;
revoke all on function public.admin_credit_accounts() from public, anon;
revoke all on function public.admin_credit_history(uuid) from public, anon;
revoke all on function public.admin_credit_adjust(uuid, int, text) from public, anon;
grant execute on function public.admin_credit_accounts() to authenticated;
grant execute on function public.admin_credit_history(uuid) to authenticated;
grant execute on function public.admin_credit_adjust(uuid, int, text) to authenticated;
insert into public.admin_fn_sections(fn, sections) values ('admin_credit_accounts', array['livreurs']), ('admin_credit_history', array['livreurs']), ('admin_credit_adjust', array['livreurs'])
  on conflict (fn) do update set sections = excluded.sections;

-- Comptes des livreurs externes déjà inscrits, avec le crédit de bienvenue
select public.credit_account_of(c) from couriers c where coalesce(c.driver_type, 'externe') = 'externe';
CREATE OR REPLACE FUNCTION public.net_request_assign(_req uuid, _tariff uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare r delivery_requests; o record; cc couriers; tries int := 0; capped boolean := true; best boolean := false; cap_hit boolean := false;
  skipped uuid[] := '{}'; mx int := public.courier_max_active(); city text; need int; ic couriers;
begin
  select * into r from delivery_requests where id = _req for update;
  if r.id is null or r.status <> 'en_attente' then return; end if;
  select d.city into city from cm_districts d where d.id = r.pickup_district_id;
  need := public.credit_need_request(r);
  loop
    tries := tries + 1;
    exit when tries > 30;
    select * into o from public.net_request_offers_raw(r.pickup_district_id, r.dropoff_district_id, r.parcel_size, r.tried || skipped, r.pickup_lat, r.pickup_lng) x
      where (_tariff is null or tries > 1 or x.tariff_id = _tariff)
        and (not best or x.distance_km is null or x.distance_km <= 10)
      order by case when best then x.done end desc nulls last, x.distance_km nulls last, x.price, x.covers_pickup desc, x.done desc limit 1;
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
    order by case when best then public.courier_delivered_count(c.id) end desc nulls last, case when best then c.created_at end asc nulls last,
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

CREATE OR REPLACE FUNCTION public.net_request_respond(_id uuid, _accept boolean, _courier uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare c couriers := public.net_courier_self(); r delivery_requests; blk text;
begin
  select * into r from delivery_requests where id = _id for update;
  if c.id is null then raise exception 'Seul le livreur sollicité peut accepter ou décliner une course, depuis l''application Prime.'; end if;
  if r.id is null or r.courier_id is distinct from c.id then raise exception 'Cette demande ne vous est pas destinée.'; end if;
  if not public.courier_device_ok(c) then raise exception 'Les courses s''acceptent uniquement dans l''application Prime, sur votre téléphone enregistré.'; end if;
  if r.status <> 'en_attente' then raise exception 'Cette demande n''est plus en attente.'; end if;
  if not _accept then
    perform public.net_req_event(r.id, 'en_attente', 'Le livreur a décliné : recherche du suivant');
    update delivery_requests set respond_before = null where id = r.id;
    perform public.net_request_assign(r.id);
    return jsonb_build_object('ok', true);
  end if;
  if c.status <> 'active' or (c.network_kind = 'independant' and c.network_status <> 'actif') or c.company_disabled then raise exception 'Votre compte n''est pas actif.'; end if;
  if public.courier_active_count(c.id) >= public.courier_max_active() then raise exception 'Vous avez déjà % courses en cours : livrez-en une avant d''en accepter une nouvelle.', public.courier_max_active(); end if;
  -- crédit (livreurs externes) et charge maximum transportée
  blk := public.courier_take_block(c, public.credit_need_request(r), r.weight_kg);
  if blk is not null then raise exception '%', blk; end if;
  update delivery_requests set status = 'accepte', accepted_at = now(), respond_before = null, updated_at = now() where id = r.id;
  perform public.net_req_event(r.id, 'accepte', 'Course acceptée par ' || split_part(c.full_name, ' ', 1));
  return jsonb_build_object('ok', true, 'courier', c.full_name);
end $function$

;
