-- ════════════════════════════════════════════════════════════════════
-- Paiements en ligne SasPay (MTN MoMo / Orange Money Cameroun).
-- Migration ADDITIVE : aucune donnée existante n'est supprimée.
--  • Interrupteur 1 : paiement à la livraison → la livraison est payée d'avance.
--  • Interrupteur 2 : paiement intégral → toute commande est payée avant d'être validée.
-- Une commande soumise à paiement n'est créée QUE si un paiement confirmé par SasPay existe
-- (vérification en base, au moment de la validation : impossible de contourner depuis le navigateur).
-- ════════════════════════════════════════════════════════════════════

create table if not exists public.payment_settings (
  id integer primary key default 1 check (id = 1),
  require_full_payment boolean not null default false,
  require_cod_delivery_deposit boolean not null default false,
  online_payment_enabled boolean not null default false,
  updated_by uuid, updated_at timestamptz not null default now()
);
insert into public.payment_settings (id) values (1) on conflict (id) do nothing;

-- Secret partagé avec le serveur du site (seule son empreinte est stockée)
create table if not exists public.payment_server_keys (
  id integer primary key default 1 check (id = 1),
  secret_hash text not null,
  created_at timestamptz not null default now()
);

create table if not exists public.payment_intents (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  user_id uuid,
  guest_email text, guest_phone text,
  customer_name text, customer_email text,
  request_key uuid not null,
  kind text not null check (kind in ('full', 'delivery')),
  amount integer not null check (amount > 0),
  currency text not null default 'XAF',
  network text not null check (network in ('mtn_cm', 'orange_cm')),
  payer_phone text not null,
  quote jsonb,
  provider text not null default 'saspay',
  provider_payment_id text,
  provider_reference text,
  checkout_url text,
  status text not null default 'created' check (status in ('created', 'pending', 'paid', 'failed', 'consumed', 'refunded')),
  charged integer, net_amount integer, fee integer,
  failure_reason text,
  paid_at timestamptz,
  order_id uuid references public.orders(id) on delete set null,
  consumed_at timestamptz,
  refund_note text, refunded_by uuid, refunded_at timestamptz
);
create unique index if not exists payment_intents_provider_uq on public.payment_intents (provider, provider_payment_id) where provider_payment_id is not null;
create index if not exists payment_intents_request_idx on public.payment_intents (request_key);
create index if not exists payment_intents_status_idx on public.payment_intents (status, created_at desc);

do $$
declare t text;
begin
  foreach t in array array['payment_settings', 'payment_server_keys', 'payment_intents'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
  end loop;
end $$;

alter table public.orders add column if not exists prepaid_fcfa integer not null default 0;
alter table public.orders add column if not exists payment_intent_id uuid;
alter table public.orders add column if not exists paid_online_at timestamptz;

-- Compte de trésorerie « SasPay » possible
alter table public.cash_accounts drop constraint if exists cash_accounts_type_check;
alter table public.cash_accounts add constraint cash_accounts_type_check check (type in ('banque', 'orange_money', 'mtn_momo', 'campay', 'saspay', 'caisse', 'autre'));

-- ───────── Règles publiques (lues par la page de paiement) ─────────
create or replace function public.payment_rules() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('require_full', s.require_full_payment, 'require_cod_deposit', s.require_cod_delivery_deposit,
    'online_enabled', s.online_payment_enabled or s.require_full_payment or s.require_cod_delivery_deposit)
  from payment_settings s where s.id = 1
$$;
grant execute on function public.payment_rules() to anon, authenticated;

-- ───────── Montant exact d'une commande, sans la créer ─────────
-- Rejoue la création de commande dans une sous-transaction annulée : mêmes contrôles et mêmes calculs
-- (stock, prix, coupon, points, livraison, Prime), aucun effet ne subsiste.
create or replace function public.checkout_dry_run(p_lines jsonb, p_details jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare res jsonb; oid uuid; g jsonb; msg text;
begin
  begin
    if auth.uid() is not null then
      oid := customer_checkout(gen_random_uuid(), p_lines, p_details);
    else
      g := guest_checkout(gen_random_uuid(), p_lines, p_details);
      select id into oid from orders where order_number = g ->> 'order_number';
    end if;
    select jsonb_build_object('total', total_fcfa, 'shipping', shipping_fee_fcfa, 'subtotal', subtotal_fcfa, 'discount', discount_fcfa,
             'points', points_used, 'payment_method', payment_method, 'cod', coalesce(payment_method, '') ilike '%livraison%')
      into res from orders where id = oid;
    raise exception using errcode = 'P0420', message = 'dry-run';
  exception
    when sqlstate 'P0420' then null;
    when others then
      get stacked diagnostics msg = message_text;
      raise exception '%', msg;
  end;
  return res;
end $$;
revoke all on function public.checkout_dry_run(jsonb, jsonb) from public, anon, authenticated;

-- ───────── Intention de paiement (créée par le client, montant calculé par la base) ─────────
create or replace function public.payment_intent_create(p_request uuid, p_lines jsonb, p_details jsonb, p_kind text, p_network text, p_phone text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  s payment_settings; q jsonb; amt int; uid uuid := auth.uid(); ph text; email text; iid uuid; recent int;
begin
  select * into s from payment_settings where id = 1;
  if not (s.online_payment_enabled or s.require_full_payment or s.require_cod_delivery_deposit) then raise exception 'Le paiement en ligne n''est pas activé.'; end if;
  if p_kind not in ('full', 'delivery') then raise exception 'Type de paiement inconnu.'; end if;
  if p_network not in ('mtn_cm', 'orange_cm') then raise exception 'Choisissez MTN Mobile Money ou Orange Money.'; end if;
  ph := right(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'), 9);
  if ph !~ '^6\d{8}$' then raise exception 'Numéro de paiement invalide : 9 chiffres commençant par 6.'; end if;
  email := lower(trim(coalesce(p_details ->> 'email', '')));
  -- limite anti-abus : 8 demandes de paiement par heure et par client
  select count(*) into recent from payment_intents
    where created_at > now() - interval '1 hour' and ((uid is not null and user_id = uid) or (uid is null and (payer_phone = ph or guest_email = email)));
  if recent >= 8 then raise exception 'Trop de tentatives de paiement : réessayez dans une heure.'; end if;

  q := checkout_dry_run(p_lines, p_details);
  if p_kind = 'full' then
    amt := (q ->> 'total')::int;
  else
    if not (q ->> 'cod')::boolean then raise exception 'L''acompte de livraison concerne le paiement à la livraison.'; end if;
    amt := (q ->> 'shipping')::int;
  end if;
  if coalesce(amt, 0) <= 0 then raise exception 'Aucun montant à payer.'; end if;

  insert into payment_intents (user_id, guest_email, guest_phone, customer_name, customer_email, request_key, kind, amount, network, payer_phone, quote)
  values (uid, case when uid is null then email end, case when uid is null then right(regexp_replace(coalesce(p_details ->> 'phone', ''), '\D', '', 'g'), 9) end,
          left(trim(coalesce(p_details ->> 'fullName', '')), 150), email, p_request, p_kind, amt, p_network, ph, q)
  returning id into iid;
  return jsonb_build_object('id', iid, 'amount', amt, 'kind', p_kind, 'total', q -> 'total', 'shipping', q -> 'shipping');
end $$;
grant execute on function public.payment_intent_create(uuid, jsonb, jsonb, text, text, text) to anon, authenticated;

-- État d'un paiement (l'identifiant est secret et aléatoire)
create or replace function public.payment_intent_status(_id uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('id', id, 'status', status, 'amount', amount, 'kind', kind, 'network', network, 'checkout_url', checkout_url,
    'order_number', (select order_number from orders where orders.id = payment_intents.order_id), 'request_key', request_key, 'failure', failure_reason)
  from payment_intents where id = _id and (user_id is null or user_id = auth.uid())
$$;
grant execute on function public.payment_intent_status(uuid) to anon, authenticated;

-- ───────── Fonctions réservées au serveur du site (secret partagé) ─────────
create or replace function public.payment_server_ok(_secret text) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select exists (select 1 from payment_server_keys k where k.id = 1 and k.secret_hash = extensions.crypt(_secret, k.secret_hash))
$$;
revoke all on function public.payment_server_ok(text) from public, anon, authenticated;

create or replace function public.payment_server_get(_secret text, _id uuid, _provider_id text default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r jsonb;
begin
  if not payment_server_ok(_secret) then raise exception 'Accès refusé.' using errcode = '42501'; end if;
  select to_jsonb(i) - 'quote' into r from payment_intents i
    where (_id is not null and i.id = _id) or (_id is null and _provider_id is not null and i.provider_payment_id = _provider_id) limit 1;
  return r;
end $$;
grant execute on function public.payment_server_get(text, uuid, text) to anon, authenticated;

-- Mise à jour par le serveur après appel à SasPay (poussée, vérification, webhook)
create or replace function public.payment_server_update(_secret text, _id uuid, _patch jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare i payment_intents; st text := _patch ->> 'status';
begin
  if not payment_server_ok(_secret) then raise exception 'Accès refusé.' using errcode = '42501'; end if;
  select * into i from payment_intents where id = _id for update;
  if i.id is null then raise exception 'Paiement introuvable.'; end if;
  -- un paiement confirmé (ou déjà utilisé / remboursé) ne recule jamais
  if i.status in ('paid', 'consumed', 'refunded') and st in ('created', 'pending', 'failed') then st := null; end if;
  if st is not null and st not in ('pending', 'paid', 'failed') then raise exception 'Statut invalide.'; end if;
  update payment_intents set
    provider_payment_id = coalesce(provider_payment_id, nullif(_patch ->> 'provider_payment_id', '')),
    provider_reference = coalesce(nullif(_patch ->> 'provider_reference', ''), provider_reference),
    checkout_url = coalesce(nullif(_patch ->> 'checkout_url', ''), checkout_url),
    status = coalesce(st, status),
    charged = coalesce(nullif(_patch ->> 'charged', '')::numeric::int, charged),
    net_amount = coalesce(nullif(_patch ->> 'net_amount', '')::numeric::int, net_amount),
    fee = coalesce(nullif(_patch ->> 'fee', '')::numeric::int, fee),
    failure_reason = case when st = 'failed' then left(coalesce(_patch ->> 'failure_reason', 'Paiement refusé ou annulé'), 300) else failure_reason end,
    paid_at = case when st = 'paid' and paid_at is null then now() else paid_at end,
    updated_at = now()
  where id = _id returning * into i;
  return jsonb_build_object('id', i.id, 'status', i.status);
end $$;
grant execute on function public.payment_server_update(text, uuid, jsonb) to anon, authenticated;

-- ───────── Verrou : une commande soumise à paiement n'existe que si le paiement est confirmé ─────────
create or replace function public.trg_orders_payment_gate() returns trigger
language plpgsql security definer set search_path = public as $$
declare o orders; s payment_settings; i payment_intents; cod boolean; need text; required int;
begin
  select * into o from orders where id = new.id;
  if o.id is null or o.status = 'Annulée' then return null; end if;
  -- commandes saisies par le Calling Center (client confirmé par téléphone) : pas de prépaiement
  if o.callcenter_agent_id is not null or coalesce(current_setting('amachia.payment_gate_off', true), '') = '1' then return null; end if;
  select * into s from payment_settings where id = 1;
  cod := coalesce(o.payment_method, '') ilike '%livraison%';
  need := case when s.require_full_payment and o.total_fcfa > 0 then 'full'
               when s.require_cod_delivery_deposit and cod and o.shipping_fee_fcfa > 0 then 'delivery' end;
  select * into i from payment_intents where request_key = o.request_key and status = 'paid' and order_id is null
    and (user_id is not distinct from o.user_id) order by paid_at desc limit 1;
  if need is null and i.id is null then return null; end if;
  if i.id is null then
    raise exception '%', case need when 'full' then 'Paiement requis : réglez la commande par Mobile Money pour la valider.'
                                  else 'Paiement de la livraison requis : réglez les frais de livraison par Mobile Money pour valider la commande.' end
      using errcode = 'P0402';
  end if;
  if need = 'full' and i.kind <> 'full' then raise exception 'Paiement intégral requis pour valider la commande.' using errcode = 'P0402'; end if;
  required := case i.kind when 'full' then o.total_fcfa else o.shipping_fee_fcfa end;
  if i.kind = 'delivery' and not cod then raise exception 'Paiement de livraison non applicable à ce mode de paiement.' using errcode = 'P0402'; end if;
  if i.amount < required then
    raise exception 'Le montant payé (% FCFA) ne couvre plus le montant de la commande (% FCFA). Contactez le service client pour le remboursement.', i.amount, required using errcode = 'P0402';
  end if;
  update payment_intents set status = 'consumed', order_id = o.id, consumed_at = now(), updated_at = now() where id = i.id;
  update orders set prepaid_fcfa = least(i.amount, o.total_fcfa), payment_intent_id = i.id, paid_online_at = i.paid_at,
    payment_method = case when i.kind = 'full' then case i.network when 'mtn_cm' then 'MTN Mobile Money (payé en ligne)' else 'Orange Money (payé en ligne)' end else payment_method end,
    payment_phone = coalesce(payment_phone, i.payer_phone)
  where id = o.id;
  return null;
end $$;
drop trigger if exists orders_payment_gate on public.orders;
create constraint trigger orders_payment_gate after insert on public.orders deferrable initially deferred
  for each row execute function public.trg_orders_payment_gate();

-- ───────── Montant à encaisser par le livreur = total − déjà payé en ligne ─────────
create or replace function public.order_cod_due(_total integer, _method text, _prepaid integer) returns integer
language sql immutable as $$ select case when coalesce(_method, '') ilike '%livraison%' then greatest(0, coalesce(_total, 0) - coalesce(_prepaid, 0)) else 0 end $$;

do $$
declare f record; def text; n int := 0;
begin
  for f in select p.oid from pg_proc p where p.pronamespace = 'public'::regnamespace
           and p.proname in ('admin_courier_daily', 'courier_order_json', 'courier_requests', 'courier_update_delivery', 'order_feed_info') loop
    def := pg_get_functiondef(f.oid);
    if position('case when o.payment_method ilike ''%livraison%'' then o.total_fcfa else 0 end' in def) > 0 then
      def := replace(def, 'case when o.payment_method ilike ''%livraison%'' then o.total_fcfa else 0 end', 'order_cod_due(o.total_fcfa, o.payment_method, o.prepaid_fcfa)');
      execute def; n := n + 1;
    end if;
  end loop;
  raise notice 'fonctions livreur mises à jour : %', n;
end $$;

-- ───────── Admin ─────────
create or replace function public.admin_payment_settings() returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform admin_guard('admin_payment_settings');
  return (select to_jsonb(s) || jsonb_build_object('by', (select full_name from admin_staff where user_id = s.updated_by),
      'server_key', exists (select 1 from payment_server_keys)) from payment_settings s where id = 1)
    || jsonb_build_object(
      'stats', (select jsonb_build_object(
          'paid_30d', coalesce(sum(amount) filter (where status in ('paid', 'consumed') and paid_at > now() - interval '30 days'), 0),
          'count_30d', count(*) filter (where status in ('paid', 'consumed') and paid_at > now() - interval '30 days'),
          'failed_30d', count(*) filter (where status = 'failed' and created_at > now() - interval '30 days'),
          'orphans', count(*) filter (where status = 'paid' and paid_at < now() - interval '30 minutes')) from payment_intents),
      'intents', (select coalesce(jsonb_agg(jsonb_build_object('id', i.id, 'created_at', i.created_at, 'kind', i.kind, 'amount', i.amount, 'network', i.network,
          'payer_phone', i.payer_phone, 'customer', i.customer_name, 'status', i.status, 'paid_at', i.paid_at, 'charged', i.charged, 'net_amount', i.net_amount,
          'provider_reference', i.provider_reference, 'failure', i.failure_reason, 'refund_note', i.refund_note,
          'order_number', (select order_number from orders where id = i.order_id)) order by i.created_at desc), '[]')
        from (select * from payment_intents order by created_at desc limit 200) i));
end $$;

create or replace function public.admin_set_payment_settings(_d jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform admin_guard('admin_set_payment_settings');
  update payment_settings set
    require_full_payment = coalesce((_d ->> 'require_full_payment')::boolean, require_full_payment),
    require_cod_delivery_deposit = coalesce((_d ->> 'require_cod_delivery_deposit')::boolean, require_cod_delivery_deposit),
    online_payment_enabled = coalesce((_d ->> 'online_payment_enabled')::boolean, online_payment_enabled),
    updated_by = auth.uid(), updated_at = now()
  where id = 1;
  perform compta_log('modification', 'payment_settings', '1', _d);
end $$;

-- Paiement reçu sans commande (prix changé, client parti…) : marqué remboursé après remboursement manuel
create or replace function public.admin_payment_mark_refunded(_id uuid, _note text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform admin_guard('admin_payment_mark_refunded');
  if coalesce(trim(_note), '') = '' then raise exception 'Indiquez comment le client a été remboursé.'; end if;
  update payment_intents set status = 'refunded', refund_note = trim(_note), refunded_by = auth.uid(), refunded_at = now(), updated_at = now()
    where id = _id and status = 'paid' and order_id is null;
  if not found then raise exception 'Seul un paiement reçu sans commande peut être marqué remboursé.'; end if;
  perform compta_log('remboursement', 'payment_intents', _id::text, jsonb_build_object('note', _note));
end $$;

insert into public.admin_fn_sections (fn, sections) values
  ('admin_payment_settings', '{parametres,finance,comptabilite}'), ('admin_set_payment_settings', '{parametres}'), ('admin_payment_mark_refunded', '{finance,comptabilite}')
on conflict (fn) do update set sections = excluded.sections;
revoke all on function public.admin_payment_settings(), public.admin_set_payment_settings(jsonb), public.admin_payment_mark_refunded(uuid, text) from public, anon;
grant execute on function public.admin_payment_settings(), public.admin_set_payment_settings(jsonb), public.admin_payment_mark_refunded(uuid, text) to authenticated;

-- ───────── Comptabilité : les paiements SasPay alimentent la trésorerie et le rapprochement ─────────
-- (compte de type « saspay » ; les encaissements sont repris automatiquement par compta_sync_movements)
do $$
declare def text;
begin
  def := pg_get_functiondef('public.compta_sync_movements()'::regprocedure);
  if position('''saspay''' in def) = 0 then
    def := replace(def, '  ), src2 as (', '    union all select ''saspay'', p.id, p.paid_at, ''in'', coalesce(p.net_amount, p.amount), ''Paiement en ligne SasPay'' || coalesce('' '' || p.provider_reference, ''''), ''commande'', p.order_id, ''saspay'',
      (select id from cash_accounts where is_active and type = ''saspay'' order by created_at limit 1)
      from payment_intents p where p.status in (''paid'', ''consumed'', ''refunded'') and p.paid_at is not null
  ), src2 as (');
    execute def;
  end if;
end $$;
