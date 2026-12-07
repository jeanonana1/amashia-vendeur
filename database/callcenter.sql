-- ════════════════════════════════════════════════════════════════════════════
-- Calling Center : agents qui prennent les commandes des clients par téléphone.
-- Additif uniquement : nouvelles tables, nouvelles colonnes sur orders, nouvelles fonctions.
-- ════════════════════════════════════════════════════════════════════════════

-- Réglage global : commission par défaut sur chaque commande livrée issue du Calling Center
create table if not exists public.callcenter_settings (
  id int primary key default 1 check (id = 1),
  commission_kind text not null default 'percent' check (commission_kind in ('percent', 'fixed')),
  commission_value numeric not null default 3 check (commission_value >= 0),
  updated_at timestamptz not null default now()
);
insert into public.callcenter_settings (id) values (1) on conflict do nothing;

create sequence if not exists public.callcenter_agent_seq;
create table if not exists public.callcenter_agents (
  id uuid primary key default gen_random_uuid(),
  agent_code text not null unique default ('CC-' || lpad(nextval('public.callcenter_agent_seq')::text, 3, '0')),
  user_id uuid unique references auth.users(id) on delete set null,
  full_name text not null,
  email text not null unique,
  phone text,
  line_phone text,              -- numéro de la ligne attribuée à l'agent
  city text,
  id_number text,
  notes text,
  commission_kind text check (commission_kind in ('percent', 'fixed')),   -- null = réglage global
  commission_value numeric check (commission_value >= 0),
  status text not null default 'active' check (status in ('active', 'suspended')),
  created_at timestamptz not null default now(),
  created_by uuid
);

create table if not exists public.callcenter_calls (
  id uuid primary key default gen_random_uuid(),
  agent_id uuid not null references public.callcenter_agents(id) on delete cascade,
  caller_phone text,
  caller_name text,
  outcome text not null default 'renseignement' check (outcome in ('commande', 'renseignement', 'rappel', 'reclamation', 'sans_suite')),
  notes text,
  callback_at timestamptz,
  callback_done boolean not null default false,
  order_id uuid references public.orders(id) on delete set null,
  created_at timestamptz not null default now()
);
create index if not exists callcenter_calls_agent_idx on public.callcenter_calls (agent_id, created_at desc);

create table if not exists public.callcenter_payouts (
  id uuid primary key default gen_random_uuid(),
  agent_id uuid not null references public.callcenter_agents(id) on delete cascade,
  amount_fcfa int not null check (amount_fcfa > 0),
  method text,
  reference text,
  note text,
  paid_at timestamptz not null default now(),
  created_by uuid
);

alter table public.orders add column if not exists callcenter_agent_id uuid references public.callcenter_agents(id) on delete set null;
alter table public.orders add column if not exists callcenter_commission_kind text;
alter table public.orders add column if not exists callcenter_commission_value numeric;
create index if not exists orders_callcenter_idx on public.orders (callcenter_agent_id) where callcenter_agent_id is not null;

-- accès uniquement par les fonctions ci-dessous
alter table public.callcenter_settings enable row level security;
alter table public.callcenter_agents enable row level security;
alter table public.callcenter_calls enable row level security;
alter table public.callcenter_payouts enable row level security;

-- Commande passée par un agent : traitée comme une commande « sans compte » du client (jamais rattachée au compte de l'agent).
do $$
declare d text;
begin
  d := pg_get_functiondef('public.customer_checkout(uuid,jsonb,jsonb)'::regprocedure);
  if position('amachia.as_guest' in d) = 0 then
    d := replace(d, 'uid uuid:=auth.uid();', 'uid uuid:=CASE WHEN current_setting(''amachia.as_guest'', true)=''1'' THEN NULL ELSE auth.uid() END;');
    if position('amachia.as_guest' in d) = 0 then raise exception 'customer_checkout : modification impossible'; end if;
    execute d;
  end if;
end $$;

-- Commission d'une commande (montant des articles après réduction × règle figée à la création)
create or replace function public.callcenter_commission(o public.orders) returns int
language sql stable set search_path = public as $$
  select case when o.callcenter_agent_id is null then 0
    when o.callcenter_commission_kind = 'fixed' then round(coalesce(o.callcenter_commission_value, 0))::int
    else round(greatest(0, coalesce(o.subtotal_fcfa, 0) - coalesce(o.discount_fcfa, 0)) * coalesce(o.callcenter_commission_value, 0) / 100.0)::int end
$$;

-- Agent connecté (relié à son compte par e-mail à sa première visite)
create or replace function public.cc_agent(_fn text) returns public.callcenter_agents
language plpgsql security definer set search_path = public as $$
declare a public.callcenter_agents; em text;
begin
  perform public.admin_guard(_fn);
  select * into a from callcenter_agents where user_id = auth.uid();
  if a.id is null then
    select email into em from auth.users where id = auth.uid();
    update callcenter_agents set user_id = auth.uid() where user_id is null and lower(email) = lower(em) returning * into a;
  end if;
  if a.id is null then raise exception 'Votre compte n''est pas enregistré comme agent du Calling Center.' using errcode = '42501'; end if;
  if a.status <> 'active' then raise exception 'Votre accès agent Calling Center est suspendu.' using errcode = '42501'; end if;
  return a;
end $$;

create or replace function public.cc_rule(a public.callcenter_agents) returns jsonb
language sql stable security definer set search_path = public as $$
  select case when a.commission_kind is not null and a.commission_value is not null
    then jsonb_build_object('kind', a.commission_kind, 'value', a.commission_value, 'custom', true)
    else (select jsonb_build_object('kind', commission_kind, 'value', commission_value, 'custom', false) from callcenter_settings where id = 1) end
$$;

create or replace function public.cc_order_json(o public.orders) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('id', o.id, 'order_number', o.order_number, 'created_at', o.created_at, 'status', o.status, 'step', o.step,
    'full_name', o.full_name, 'phone', o.contact_phone, 'city', o.city, 'district', o.district, 'total', o.total_fcfa, 'subtotal', o.subtotal_fcfa,
    'commission', public.callcenter_commission(o), 'earned', o.status = 'Livrée', 'delivered_at', o.delivered_at,
    'items', (select coalesce(jsonb_agg(jsonb_build_object('title', i.product_title, 'qty', i.quantity, 'color', i.color, 'size', i.size) order by i.id), '[]') from order_items i where i.order_id = o.id))
$$;

-- ── Espace de l'agent ──
create or replace function public.cc_me() returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.callcenter_agents; earned int; paid int;
begin
  a := public.cc_agent('cc_me');
  select coalesce(sum(public.callcenter_commission(o)) filter (where o.status = 'Livrée'), 0) into earned from orders o where o.callcenter_agent_id = a.id;
  select coalesce(sum(amount_fcfa), 0) into paid from callcenter_payouts where agent_id = a.id;
  return jsonb_build_object(
    'agent', jsonb_build_object('id', a.id, 'code', a.agent_code, 'full_name', a.full_name, 'email', a.email, 'phone', a.phone, 'line_phone', a.line_phone, 'city', a.city, 'since', a.created_at),
    'rule', public.cc_rule(a),
    'stats', (select jsonb_build_object(
        'orders', count(*), 'delivered', count(*) filter (where status = 'Livrée'), 'cancelled', count(*) filter (where status = 'Annulée'),
        'pending', count(*) filter (where status not in ('Livrée', 'Annulée')),
        'today', count(*) filter (where created_at >= date_trunc('day', now() at time zone 'Africa/Douala') at time zone 'Africa/Douala'),
        'month', count(*) filter (where created_at >= date_trunc('month', now() at time zone 'Africa/Douala') at time zone 'Africa/Douala'),
        'revenue', coalesce(sum(total_fcfa) filter (where status = 'Livrée'), 0),
        'pending_commission', coalesce(sum(public.callcenter_commission(o)) filter (where status not in ('Livrée', 'Annulée')), 0))
      from orders o where o.callcenter_agent_id = a.id)
      || jsonb_build_object('earned', earned, 'paid', paid, 'balance', earned - paid,
        'calls_today', (select count(*) from callcenter_calls where agent_id = a.id and created_at >= date_trunc('day', now() at time zone 'Africa/Douala') at time zone 'Africa/Douala'),
        'calls', (select count(*) from callcenter_calls where agent_id = a.id)),
    'orders', (select coalesce(jsonb_agg(public.cc_order_json(o) order by o.created_at desc), '[]') from (select * from orders where callcenter_agent_id = a.id order by created_at desc limit 60) o),
    'calls', (select coalesce(jsonb_agg(to_jsonb(c) - 'agent_id' order by c.created_at desc), '[]') from (select c.*, o.order_number from callcenter_calls c left join orders o on o.id = c.order_id where c.agent_id = a.id order by c.created_at desc limit 60) c),
    'callbacks', (select coalesce(jsonb_agg(to_jsonb(c) - 'agent_id' order by c.callback_at), '[]') from callcenter_calls c where c.agent_id = a.id and c.outcome = 'rappel' and not c.callback_done),
    'payouts', (select coalesce(jsonb_agg(to_jsonb(p) - 'agent_id' - 'created_by' order by p.paid_at desc), '[]') from callcenter_payouts p where p.agent_id = a.id)
  );
end $$;

-- Recherche de produits à proposer au client
create or replace function public.cc_products(_q text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.callcenter_agents; q text := btrim(coalesce(_q, ''));
begin
  a := public.cc_agent('cc_products');
  return (select coalesce(jsonb_agg(x), '[]') from (
    select p.id, p.title, p.price_fcfa as price, p.stock, p.ref_no, p.sku, p.colors, p.sizes, p.images->>0 as image, s.name as seller
    from products p left join sellers s on s.id = p.seller_id
    where p.is_published and p.stock > 0
      and (q = '' or p.title ilike '%' || q || '%' or p.sku ilike q || '%' or p.ref_no::text = q)
    order by (q <> '' and p.title ilike q || '%') desc, p.updated_at desc nulls last
    limit 24) x);
end $$;

-- Quartiers d'une ville (livraison Amachia)
create or replace function public.cc_districts(_city text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.callcenter_agents;
begin
  a := public.cc_agent('cc_districts');
  return jsonb_build_object('local', public.is_local_city(_city),
    'districts', (select coalesce(jsonb_agg(name order by name), '[]') from cm_districts where is_active and lower(city) = lower(btrim(coalesce(_city, '')))));
end $$;

-- Client déjà connu (commandes précédentes avec ce numéro)
create or replace function public.cc_lookup(_phone text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.callcenter_agents; d text := right(regexp_replace(coalesce(_phone, ''), '\D', '', 'g'), 9);
begin
  a := public.cc_agent('cc_lookup');
  if length(d) < 9 then return jsonb_build_object('orders', 0); end if;
  return (select jsonb_build_object('orders', count(*),
      'last', (select jsonb_build_object('full_name', o.full_name, 'email', o.contact_email, 'city', o.city, 'district', o.district, 'address', o.address_details, 'at', o.created_at)
               from orders o where right(regexp_replace(o.contact_phone, '\D', '', 'g'), 9) = d order by o.created_at desc limit 1),
      'delivered', count(*) filter (where status = 'Livrée'), 'cancelled', count(*) filter (where status = 'Annulée'))
    from orders where right(regexp_replace(contact_phone, '\D', '', 'g'), 9) = d);
end $$;

-- Devis : sous-total, frais de livraison (ou agences d'expédition hors ville desservie), total
create or replace function public.cc_quote(_lines jsonb, _city text, _district text, _agency uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.callcenter_agents; sub int := 0; l jsonb; q jsonb; heavy jsonb; fee int;
begin
  a := public.cc_agent('cc_quote');
  for l in select value from jsonb_array_elements(coalesce(_lines, '[]')) loop
    sub := sub + public.product_variant_price((l->>'productId')::uuid, nullif(l->>'color', ''), nullif(l->>'size', '')) * greatest(1, (l->>'quantity')::int);
  end loop;
  q := public.delivery_quote_base(_city, sub, _district, _agency);
  heavy := public.delivery_heavy_fee((select jsonb_agg(jsonb_build_object('productId', value->>'productId', 'qty', (value->>'quantity')::int)) from jsonb_array_elements(coalesce(_lines, '[]'))));
  fee := coalesce((q->>'fee')::int, 0) + coalesce((heavy->>'total')::int, 0);
  return q || jsonb_build_object('subtotal', sub, 'fee', fee, 'heavy', coalesce((heavy->>'total')::int, 0), 'total', sub + fee);
end $$;

-- Journal des appels
create or replace function public.cc_log_call(_c jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare a public.callcenter_agents; id_ uuid; o text := coalesce(_c->>'outcome', 'renseignement');
begin
  a := public.cc_agent('cc_log_call');
  if o not in ('commande', 'renseignement', 'rappel', 'reclamation', 'sans_suite') then raise exception 'Résultat d''appel invalide.'; end if;
  if o = 'rappel' and nullif(_c->>'callback_at', '') is null then raise exception 'Indiquez quand rappeler le client.'; end if;
  insert into callcenter_calls (agent_id, caller_phone, caller_name, outcome, notes, callback_at)
  values (a.id, nullif(btrim(_c->>'phone'), ''), nullif(btrim(_c->>'name'), ''), o, nullif(btrim(_c->>'notes'), ''), nullif(_c->>'callback_at', '')::timestamptz)
  returning id into id_;
  return id_;
end $$;

create or replace function public.cc_callback_done(_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare a public.callcenter_agents;
begin
  a := public.cc_agent('cc_callback_done');
  update callcenter_calls set callback_done = true where id = _id and agent_id = a.id;
end $$;

-- Création de la commande du client par l'agent (mêmes contrôles que le site : stock, prix, livraison, coupon)
create or replace function public.cc_create_order(_c jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.callcenter_agents; r jsonb; d jsonb := coalesce(_c->'details', '{}'); oid uuid; o public.orders; ph text; em text;
begin
  a := public.cc_agent('cc_create_order');
  ph := regexp_replace(coalesce(d->>'phone', ''), '\D', '', 'g');
  if ph ~ '^237' and length(ph) = 12 then ph := substr(ph, 4); end if;
  if ph !~ '^6\d{8}$' then raise exception 'Numéro du client invalide : 9 chiffres commençant par 6.'; end if;
  em := lower(btrim(coalesce(d->>'email', '')));
  if em <> '' and em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Adresse e-mail du client invalide.'; end if;
  r := public.cc_rule(a);
  perform set_config('amachia.as_guest', '1', true);
  oid := public.customer_checkout(coalesce(nullif(_c->>'requestKey', '')::uuid, gen_random_uuid()), _c->'lines',
    d || jsonb_build_object('guest', 'true', 'points', null, 'phone', '+237 ' || substr(ph, 1, 1) || ' ' || substr(ph, 2, 2) || ' ' || substr(ph, 4, 2) || ' ' || substr(ph, 6, 2) || ' ' || substr(ph, 8, 2), 'email', nullif(em, '')));
  perform set_config('amachia.as_guest', '', true);
  update orders set callcenter_agent_id = a.id, callcenter_commission_kind = r->>'kind', callcenter_commission_value = (r->>'value')::numeric,
    traffic_channel = coalesce(traffic_channel, 'callcenter'), is_guest = true
  where id = oid and callcenter_agent_id is null
  returning * into o;
  if o.id is null then select * into o from orders where id = oid; end if;
  insert into callcenter_calls (agent_id, caller_phone, caller_name, outcome, notes, order_id)
  values (a.id, ph, nullif(btrim(d->>'fullName'), ''), 'commande', nullif(btrim(_c->>'notes'), ''), o.id);
  return jsonb_build_object('id', o.id, 'order_number', o.order_number, 'total', o.total_fcfa, 'commission', public.callcenter_commission(o));
end $$;

-- ── Administration ──
create or replace function public.admin_callcenter_overview(_from date, _to date) returns jsonb
language plpgsql security definer set search_path = public as $$
declare f timestamptz := coalesce(_from, '2000-01-01')::timestamp at time zone 'Africa/Douala';
        t timestamptz := (coalesce(_to, (now() at time zone 'Africa/Douala')::date) + 1)::timestamp at time zone 'Africa/Douala';
begin
  perform public.admin_guard('admin_callcenter_overview');
  return jsonb_build_object(
    'settings', (select to_jsonb(s) from callcenter_settings s where id = 1),
    'totals', (select jsonb_build_object('orders', count(*), 'delivered', count(*) filter (where status = 'Livrée'),
        'pending', count(*) filter (where status not in ('Livrée', 'Annulée')), 'cancelled', count(*) filter (where status = 'Annulée'),
        'revenue', coalesce(sum(total_fcfa) filter (where status = 'Livrée'), 0), 'revenue_pending', coalesce(sum(total_fcfa) filter (where status not in ('Livrée', 'Annulée')), 0),
        'commission', coalesce(sum(public.callcenter_commission(o)) filter (where status = 'Livrée'), 0))
      from orders o where callcenter_agent_id is not null and created_at >= f and created_at < t),
    'due', (select coalesce(sum(public.callcenter_commission(o)) filter (where status = 'Livrée'), 0) from orders o where callcenter_agent_id is not null)
           - (select coalesce(sum(amount_fcfa), 0) from callcenter_payouts),
    'agents', (select coalesce(jsonb_agg(x order by x->>'full_name'), '[]') from (
      select to_jsonb(a) - 'created_by' || jsonb_build_object('rule', public.cc_rule(a), 'linked', a.user_id is not null,
        'orders', (select count(*) from orders o where o.callcenter_agent_id = a.id and created_at >= f and created_at < t),
        'delivered', (select count(*) from orders o where o.callcenter_agent_id = a.id and status = 'Livrée' and created_at >= f and created_at < t),
        'revenue', (select coalesce(sum(total_fcfa), 0) from orders o where o.callcenter_agent_id = a.id and status = 'Livrée' and created_at >= f and created_at < t),
        'commission', (select coalesce(sum(public.callcenter_commission(o)), 0) from orders o where o.callcenter_agent_id = a.id and status = 'Livrée' and created_at >= f and created_at < t),
        'calls', (select count(*) from callcenter_calls c where c.agent_id = a.id and created_at >= f and created_at < t),
        'earned_all', (select coalesce(sum(public.callcenter_commission(o)), 0) from orders o where o.callcenter_agent_id = a.id and status = 'Livrée'),
        'paid_all', (select coalesce(sum(amount_fcfa), 0) from callcenter_payouts p where p.agent_id = a.id)) as x
      from callcenter_agents a) s),
    'orders', (select coalesce(jsonb_agg(public.cc_order_json(o) || jsonb_build_object('agent', a.full_name, 'agent_code', a.agent_code) order by o.created_at desc), '[]')
      from (select * from orders where callcenter_agent_id is not null and created_at >= f and created_at < t order by created_at desc limit 200) o join callcenter_agents a on a.id = o.callcenter_agent_id),
    'payouts', (select coalesce(jsonb_agg(to_jsonb(p) || jsonb_build_object('agent', a.full_name) order by p.paid_at desc), '[]')
      from (select * from callcenter_payouts order by paid_at desc limit 100) p join callcenter_agents a on a.id = p.agent_id)
  );
end $$;

-- Ajout d'un agent : fiche agent + invitation à l'espace admin (accès « Calling Center » uniquement)
create or replace function public.admin_add_callcenter_agent(_a jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare em text := lower(btrim(coalesce(_a->>'email', ''))); ag public.callcenter_agents; inv jsonb; st public.admin_staff;
begin
  perform public.admin_guard('admin_add_callcenter_agent');
  if coalesce(btrim(_a->>'full_name'), '') = '' then raise exception 'Indiquez le nom de l''agent.'; end if;
  if em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Adresse e-mail invalide.'; end if;
  if exists (select 1 from callcenter_agents where lower(email) = em) then raise exception 'Cet agent existe déjà.'; end if;
  insert into callcenter_agents (full_name, email, phone, line_phone, city, id_number, notes, commission_kind, commission_value, created_by)
  values (btrim(_a->>'full_name'), em, nullif(btrim(_a->>'phone'), ''), nullif(btrim(_a->>'line_phone'), ''), nullif(btrim(_a->>'city'), ''),
    nullif(btrim(_a->>'id_number'), ''), nullif(btrim(_a->>'notes'), ''),
    nullif(_a->>'commission_kind', ''), nullif(_a->>'commission_value', '')::numeric, auth.uid())
  returning * into ag;
  select * into st from admin_staff where lower(email) = em;
  if st.user_id is not null then
    -- déjà membre de l'équipe : on ajoute simplement l'accès Calling Center
    update admin_staff set permissions = array(select distinct unnest(permissions || array['callcenter'])), updated_at = now() where user_id = st.user_id;
    update callcenter_agents set user_id = st.user_id where id = ag.id;
    return jsonb_build_object('agent', to_jsonb(ag), 'token', null, 'existing_staff', true);
  end if;
  inv := public.admin_invite_staff(jsonb_build_object('email', em, 'full_name', ag.full_name, 'phone', ag.phone, 'job_title', 'Agent Calling Center ' || ag.agent_code,
    'city', ag.city, 'id_number', ag.id_number, 'is_super', false, 'permissions', jsonb_build_array('callcenter')));
  return jsonb_build_object('agent', to_jsonb(ag), 'token', inv->>'token', 'existing_staff', false);
end $$;

create or replace function public.admin_save_callcenter_agent(_id uuid, _a jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_save_callcenter_agent');
  if coalesce(btrim(_a->>'full_name'), '') = '' then raise exception 'Indiquez le nom de l''agent.'; end if;
  update callcenter_agents set full_name = btrim(_a->>'full_name'), phone = nullif(btrim(_a->>'phone'), ''), line_phone = nullif(btrim(_a->>'line_phone'), ''),
    city = nullif(btrim(_a->>'city'), ''), id_number = nullif(btrim(_a->>'id_number'), ''), notes = nullif(btrim(_a->>'notes'), ''),
    commission_kind = nullif(_a->>'commission_kind', ''), commission_value = nullif(_a->>'commission_value', '')::numeric,
    status = case when _a->>'status' in ('active', 'suspended') then _a->>'status' else status end
  where id = _id;
  if not found then raise exception 'Agent introuvable.'; end if;
end $$;

create or replace function public.admin_set_callcenter_settings(_kind text, _value numeric) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_set_callcenter_settings');
  if _kind not in ('percent', 'fixed') or _value is null or _value < 0 or (_kind = 'percent' and _value > 100) then raise exception 'Commission invalide.'; end if;
  update callcenter_settings set commission_kind = _kind, commission_value = _value, updated_at = now() where id = 1;
end $$;

create or replace function public.admin_pay_callcenter(_agent uuid, _amount int, _method text, _reference text, _note text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_pay_callcenter');
  if coalesce(_amount, 0) <= 0 then raise exception 'Montant invalide.'; end if;
  if not exists (select 1 from callcenter_agents where id = _agent) then raise exception 'Agent introuvable.'; end if;
  insert into callcenter_payouts (agent_id, amount_fcfa, method, reference, note, created_by)
  values (_agent, _amount, nullif(btrim(_method), ''), nullif(btrim(_reference), ''), nullif(btrim(_note), ''), auth.uid());
end $$;

-- sections : « callcenter » = espace agent ; « callcenter_admin » = pilotage, commissions, paiements
insert into public.admin_fn_sections (fn, sections) values
  ('cc_me', '{callcenter}'), ('cc_products', '{callcenter}'), ('cc_districts', '{callcenter}'), ('cc_lookup', '{callcenter}'),
  ('cc_quote', '{callcenter}'), ('cc_log_call', '{callcenter}'), ('cc_callback_done', '{callcenter}'), ('cc_create_order', '{callcenter}'),
  ('admin_callcenter_overview', '{callcenter_admin}'), ('admin_save_callcenter_agent', '{callcenter_admin}'),
  ('admin_set_callcenter_settings', '{callcenter_admin}'), ('admin_pay_callcenter', '{callcenter_admin}'), ('admin_add_callcenter_agent', '{callcenter_admin}')
on conflict (fn) do update set sections = excluded.sections;

revoke all on function public.cc_agent(text), public.cc_rule(public.callcenter_agents), public.cc_order_json(public.orders), public.callcenter_commission(public.orders) from public, anon;
grant execute on function public.cc_me(), public.cc_products(text), public.cc_districts(text), public.cc_lookup(text), public.cc_quote(jsonb, text, text, uuid),
  public.cc_log_call(jsonb), public.cc_callback_done(uuid), public.cc_create_order(jsonb), public.admin_callcenter_overview(date, date),
  public.admin_add_callcenter_agent(jsonb), public.admin_save_callcenter_agent(uuid, jsonb), public.admin_set_callcenter_settings(text, numeric),
  public.admin_pay_callcenter(uuid, int, text, text, text) to authenticated;
