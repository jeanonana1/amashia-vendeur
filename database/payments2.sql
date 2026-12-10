-- ════════════════════════════════════════════════════════════════════
-- Paiements v2 : abonnement Prime payé en ligne (Orange Money, MTN MoMo, carte),
-- activation automatique dès la confirmation, diagnostic des refus de l'opérateur.
-- Migration ADDITIVE.
-- ════════════════════════════════════════════════════════════════════

alter table public.payment_intents drop constraint if exists payment_intents_kind_check;
alter table public.payment_intents add constraint payment_intents_kind_check check (kind in ('full', 'delivery', 'prime'));
alter table public.payment_intents drop constraint if exists payment_intents_network_check;
alter table public.payment_intents add constraint payment_intents_network_check check (network in ('mtn_cm', 'orange_cm', 'card'));
alter table public.payment_intents add column if not exists prime_subscription_id uuid references public.prime_subscriptions(id) on delete set null;
alter table public.payment_intents add column if not exists provider_note text;
alter table public.payment_intents add column if not exists return_path text;

-- ───────── Démarrer le paiement d'un abonnement Prime ─────────
create or replace function public.prime_payment_start(_plan uuid, _accept boolean, _auto_renew boolean, _network text, _phone text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); pl prime_plans; ps prime_settings; sid uuid; iid uuid; ph text; recent int; v_email text; nm text;
begin
  if uid is null then raise exception 'Connectez-vous pour rejoindre Prime.'; end if;
  if not coalesce(_accept, false) then raise exception 'Vous devez accepter les conditions de l''abonnement Prime.'; end if;
  if _network not in ('mtn_cm', 'orange_cm', 'card') then raise exception 'Choisissez Orange Money, MTN Mobile Money ou la carte bancaire.'; end if;
  ph := right(regexp_replace(coalesce(_phone, ''), '\D', '', 'g'), 9);
  if _network <> 'card' and ph !~ '^6\d{8}$' then raise exception 'Numéro de paiement invalide : 9 chiffres commençant par 6.'; end if;
  if _network = 'card' and ph !~ '^6\d{8}$' then ph := coalesce(nullif(right(regexp_replace(coalesce((select phone from profiles where id = uid), ''), '\D', '', 'g'), 9), ''), '600000000'); end if;
  select * into pl from prime_plans where id = _plan and is_active;
  if pl.id is null then raise exception 'Cette formule n''est plus disponible.'; end if;
  if coalesce(pl.price, 0) <= 0 then raise exception 'Prix de la formule invalide.'; end if;
  select count(*) into recent from payment_intents where user_id = uid and created_at > now() - interval '1 hour';
  if recent >= 8 then raise exception 'Trop de tentatives de paiement : réessayez dans une heure.'; end if;
  perform pg_advisory_xact_lock(hashtextextended('prime-' || uid::text, 0));
  select * into ps from prime_settings where id = 1;
  -- une seule demande en attente : on la met à jour (formule, prix, moyen de paiement)
  select id into sid from prime_subscriptions where user_id = uid and status = 'en_attente' order by created_at desc limit 1;
  if sid is null then
    insert into prime_subscriptions (user_id, plan_id, status, is_active, auto_renew, payment_method, price_fcfa, accepted_terms_at, terms_version)
    values (uid, pl.id, 'en_attente', false, coalesce(_auto_renew, false),
            case _network when 'orange_cm' then 'Orange Money' when 'mtn_cm' then 'Mobile Money' else 'Carte bancaire' end,
            pl.price, now(), coalesce(ps.terms_version, '2026-11'))
    returning id into sid;
  else
    update prime_subscriptions set plan_id = pl.id, price_fcfa = pl.price, auto_renew = coalesce(_auto_renew, false), accepted_terms_at = now(),
      payment_method = case _network when 'orange_cm' then 'Orange Money' when 'mtn_cm' then 'Mobile Money' else 'Carte bancaire' end
    where id = sid;
  end if;
  select lower(p.email), p.full_name into v_email, nm from profiles p where p.id = uid;
  insert into payment_intents (user_id, customer_name, customer_email, request_key, kind, amount, network, payer_phone, prime_subscription_id, return_path)
  values (uid, nm, coalesce(v_email, (select lower(u.email) from auth.users u where u.id = uid)), gen_random_uuid(), 'prime', pl.price, _network, ph, sid, '/prime')
  returning id into iid;
  return jsonb_build_object('id', iid, 'amount', pl.price, 'kind', 'prime', 'subscription', sid);
end $$;
grant execute on function public.prime_payment_start(uuid, boolean, boolean, text, text) to authenticated;

-- ───────── Activation d'un abonnement payé (appelée uniquement par la base) ─────────
create or replace function public.prime_activate_paid(_intent uuid) returns void
language plpgsql security definer set search_path = public as $$
declare i payment_intents; s prime_subscriptions; pl prime_plans; cur timestamptz;
begin
  select * into i from payment_intents where id = _intent for update;
  if i.id is null or i.kind <> 'prime' or i.status <> 'paid' or i.prime_subscription_id is null then return; end if;
  select * into s from prime_subscriptions where id = i.prime_subscription_id for update;
  if s.id is null then return; end if;
  if s.status = 'en_attente' then
    select * into pl from prime_plans where id = s.plan_id;
    select max(expires_at) into cur from prime_subscriptions where user_id = s.user_id and is_active and expires_at > now() and id <> s.id;
    update prime_subscriptions set status = 'actif', is_active = true,
      starts_at = coalesce(cur, now()),
      expires_at = coalesce(cur, now()) + make_interval(days => coalesce(pl.duration_days, pl.months * 30, 30)),
      amount_paid = i.amount, payment_ref = coalesce(i.provider_reference, i.provider_payment_id)
    where id = s.id;
  end if;
  update payment_intents set status = 'consumed', consumed_at = now(), updated_at = now() where id = i.id;
end $$;
revoke all on function public.prime_activate_paid(uuid) from public, anon, authenticated;

-- ───────── Mise à jour par le serveur : note de l'opérateur + activation Prime ─────────
create or replace function public.payment_server_update(_secret text, _id uuid, _patch jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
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
    status = coalesce(st, status),
    charged = coalesce(nullif(_patch ->> 'charged', '')::numeric::int, charged),
    net_amount = coalesce(nullif(_patch ->> 'net_amount', '')::numeric::int, net_amount),
    fee = coalesce(nullif(_patch ->> 'fee', '')::numeric::int, fee),
    failure_reason = case when st = 'failed' then left(coalesce(nullif(_patch ->> 'failure_reason', ''), nullif(_patch ->> 'provider_note', ''), 'Paiement refusé ou annulé'), 300) else failure_reason end,
    paid_at = case when st = 'paid' and paid_at is null then now() else paid_at end,
    updated_at = now()
  where id = _id returning * into i;
  if i.kind = 'prime' and i.status = 'paid' then perform prime_activate_paid(i.id); select * into i from payment_intents where id = _id; end if;
  return jsonb_build_object('id', i.id, 'status', i.status);
end $$;
grant execute on function public.payment_server_update(text, uuid, jsonb) to anon, authenticated;

-- statut visible par le client (ajoute le type et la note de l'opérateur)
create or replace function public.payment_intent_status(_id uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('id', id, 'status', status, 'amount', amount, 'kind', kind, 'network', network, 'checkout_url', checkout_url,
    'order_number', (select order_number from orders where orders.id = payment_intents.order_id), 'request_key', request_key,
    'failure', failure_reason, 'note', provider_note)
  from payment_intents where id = _id and (user_id is null or user_id = auth.uid())
$$;
grant execute on function public.payment_intent_status(uuid) to anon, authenticated;

-- Admin : type Prime et note de l'opérateur dans la liste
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
          'orphans', count(*) filter (where status = 'paid' and kind <> 'prime' and paid_at < now() - interval '30 minutes')) from payment_intents),
      'intents', (select coalesce(jsonb_agg(jsonb_build_object('id', i.id, 'created_at', i.created_at, 'kind', i.kind, 'amount', i.amount, 'network', i.network,
          'payer_phone', i.payer_phone, 'customer', i.customer_name, 'status', i.status, 'paid_at', i.paid_at, 'charged', i.charged, 'net_amount', i.net_amount,
          'provider_reference', i.provider_reference, 'failure', i.failure_reason, 'note', i.provider_note, 'refund_note', i.refund_note,
          'order_number', (select order_number from orders where id = i.order_id),
          'prime_plan', (select p.name from prime_subscriptions ps join prime_plans p on p.id = ps.plan_id where ps.id = i.prime_subscription_id)) order by i.created_at desc), '[]')
        from (select * from payment_intents order by created_at desc limit 200) i));
end $$;
