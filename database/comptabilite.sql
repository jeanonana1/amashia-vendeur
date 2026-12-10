-- ════════════════════════════════════════════════════════════════════
-- Comptabilité / Pilotage (admin) — migration ADDITIVE uniquement.
-- Montants en FCFA entiers. Aucune donnée existante n'est modifiée.
-- ════════════════════════════════════════════════════════════════════

-- ───────────── 1. Tables ─────────────
create table if not exists public.cash_accounts (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(trim(name)) > 0),
  type text not null default 'caisse' check (type in ('banque', 'orange_money', 'mtn_momo', 'campay', 'caisse', 'autre')),
  opening_balance integer not null default 0,
  opening_date date not null default current_date,
  current_balance integer not null default 0,
  last_updated timestamptz not null default now(),
  source text not null default 'manuel' check (source in ('manuel', 'api')),
  number_hint text,
  is_active boolean not null default true,
  note text,
  created_by uuid, created_at timestamptz not null default now(),
  updated_by uuid, updated_at timestamptz not null default now()
);

create table if not exists public.expenses (
  id uuid primary key default gen_random_uuid(),
  date date not null default current_date,
  category text not null check (category in ('salaires', 'loyer', 'marketing', 'tech', 'logistique', 'frais_bancaires', 'divers')),
  label text not null check (length(trim(label)) > 0),
  amount integer not null check (amount > 0),
  vat_amount integer not null default 0 check (vat_amount >= 0),
  recurring boolean not null default false,
  period text not null default 'ponctuel' check (period in ('ponctuel', 'mensuel', 'trimestriel', 'annuel')),
  end_date date,
  account_id uuid references public.cash_accounts(id) on delete set null,
  supplier text,
  attachment_url text,
  note text,
  created_by uuid, created_at timestamptz not null default now(),
  updated_by uuid, updated_at timestamptz not null default now(),
  archived_at timestamptz, archived_by uuid,
  check (vat_amount <= amount)
);
create index if not exists expenses_date_idx on public.expenses (date) where archived_at is null;

create table if not exists public.cash_movements (
  id uuid primary key default gen_random_uuid(),
  account_id uuid not null references public.cash_accounts(id),
  date timestamptz not null default now(),
  direction text not null check (direction in ('in', 'out')),
  amount integer not null check (amount > 0),
  motif text not null default '',
  category text not null default 'autre',
  linked_order_id uuid references public.orders(id) on delete set null,
  source text not null default 'manuel',
  source_id uuid,
  created_by uuid, created_at timestamptz not null default now(),
  cancelled_at timestamptz, cancelled_by uuid, cancel_reason text
);
create unique index if not exists cash_movements_source_uq on public.cash_movements (source, source_id) where source_id is not null;
create index if not exists cash_movements_date_idx on public.cash_movements (date) where cancelled_at is null;
create index if not exists cash_movements_account_idx on public.cash_movements (account_id, date);

create table if not exists public.tax_config (
  id uuid primary key default gen_random_uuid(),
  effective_from date not null default current_date,
  vat_rate numeric(5,2) not null default 19.25 check (vat_rate >= 0 and vat_rate < 100),
  vat_applies boolean not null default true,
  prices_include_vat boolean not null default true,
  income_tax_rate numeric(5,2) not null default 33 check (income_tax_rate >= 0 and income_tax_rate < 100),
  min_tax_rate numeric(5,2) not null default 2.2 check (min_tax_rate >= 0 and min_tax_rate < 100),
  rounding text not null default 'unite' check (rounding in ('unite', 'dizaine', 'centaine')),
  vat_due_day integer not null default 15 check (vat_due_day between 1 and 28),
  note text,
  created_by uuid, created_at timestamptz not null default now()
);

create table if not exists public.commission_config (
  id uuid primary key default gen_random_uuid(),
  effective_from date not null default current_date,
  service_fee_pct numeric(6,3) not null default 0 check (service_fee_pct >= 0 and service_fee_pct < 100),
  payment_fee_om_pct numeric(6,3) not null default 0 check (payment_fee_om_pct >= 0 and payment_fee_om_pct < 100),
  payment_fee_momo_pct numeric(6,3) not null default 0 check (payment_fee_momo_pct >= 0 and payment_fee_momo_pct < 100),
  cod_fee_pct numeric(6,3) not null default 0 check (cod_fee_pct >= 0 and cod_fee_pct < 100),
  note text,
  created_by uuid, created_at timestamptz not null default now()
);

create table if not exists public.compta_settings (
  id integer primary key default 1 check (id = 1),
  alerts jsonb not null default '{"runway_green": 6, "runway_orange": 3, "result_band": 50000, "cash_low": 500000, "cod_orange_days": 2, "cod_red_days": 5, "vat_warn_days": 7}'::jsonb,
  updated_by uuid, updated_at timestamptz not null default now()
);

create table if not exists public.provisions (
  id uuid primary key default gen_random_uuid(),
  kind text not null check (kind in ('tva', 'impot', 'remboursements', 'litiges', 'autre')),
  period_start date not null,
  period_end date not null,
  computed_amount integer not null default 0,
  adjusted_amount integer,
  status text not null default 'ouverte' check (status in ('ouverte', 'reversee', 'annulee')),
  note text,
  created_by uuid, created_at timestamptz not null default now(),
  updated_by uuid, updated_at timestamptz not null default now(),
  settled_at timestamptz,
  check (period_end >= period_start)
);

create table if not exists public.reconciliation_records (
  id uuid primary key default gen_random_uuid(),
  source text not null check (source in ('orange_money', 'mtn_momo', 'campay', 'banque', 'autre')),
  external_ref text,
  paid_at timestamptz,
  amount integer,
  payer_phone text,
  label text,
  order_id uuid references public.orders(id) on delete set null,
  expected_amount integer,
  status text not null default 'pending' check (status in ('pending', 'matched', 'orphan_payment', 'unpaid_order', 'amount_mismatch', 'resolved')),
  auto boolean not null default true,
  resolution_note text, resolved_by uuid, resolved_at timestamptz,
  batch_id uuid, account_id uuid references public.cash_accounts(id) on delete set null,
  imported_by uuid, created_at timestamptz not null default now(), updated_at timestamptz not null default now()
);
create unique index if not exists recon_ref_uq on public.reconciliation_records (source, external_ref) where external_ref is not null;
create unique index if not exists recon_unpaid_uq on public.reconciliation_records (order_id) where external_ref is null and order_id is not null;
create index if not exists recon_status_idx on public.reconciliation_records (status);

create table if not exists public.finance_audit_log (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  user_id uuid, user_name text,
  action text not null,
  entity text not null,
  entity_id text,
  details jsonb
);
create index if not exists finance_audit_log_at_idx on public.finance_audit_log (at desc);

-- index utiles aux calculs (dates / statuts / jointures)
create index if not exists orders_delivered_at_compta_idx on public.orders (delivered_at) where status = 'Livrée';
create index if not exists orders_created_at_compta_idx on public.orders (created_at);
create index if not exists deliveries_order_compta_idx on public.deliveries (order_id);
create index if not exists deliveries_courier_compta_idx on public.deliveries (courier_id, delivered_at) where status = 'delivered';
create index if not exists prime_subs_created_compta_idx on public.prime_subscriptions (created_at);
create index if not exists order_items_seller_compta_idx on public.order_items (seller_id);

-- valeurs par défaut (une seule fois)
insert into public.tax_config (effective_from, note)
  select date '2020-01-01', 'Paramètres initiaux (TVA Cameroun 19,25 %)' where not exists (select 1 from public.tax_config);
insert into public.commission_config (effective_from, note)
  select date '2020-01-01', 'Paramètres initiaux : les taux de commission restent ceux des catégories' where not exists (select 1 from public.commission_config);
insert into public.compta_settings (id) values (1) on conflict (id) do nothing;

-- ───────────── 2. Accès (RLS) ─────────────
create or replace function public.compta_can_read() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.admin_staff s
    where s.user_id = auth.uid() and s.status = 'active' and (s.is_super or 'comptabilite' = any(s.permissions)))
    and public.has_role(auth.uid(), 'admin'::app_role)
$$;
revoke all on function public.compta_can_read() from public, anon;
grant execute on function public.compta_can_read() to authenticated;

do $$
declare t text;
begin
  foreach t in array array['cash_accounts', 'expenses', 'cash_movements', 'tax_config', 'commission_config', 'compta_settings', 'provisions', 'reconciliation_records', 'finance_audit_log'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon', t);
    execute format('revoke insert, update, delete, truncate on public.%I from authenticated', t);
    execute format('grant select on public.%I to authenticated', t);
    if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = t and policyname = 'compta_read') then
      execute format('create policy compta_read on public.%I for select to authenticated using (public.compta_can_read())', t);
    end if;
  end loop;
end $$;

-- ───────────── 3. Journal automatique des modifications ─────────────
create or replace function public.compta_audit_trg() returns trigger
language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); nm text; diff jsonb;
begin
  select full_name into nm from admin_staff where user_id = uid;
  if tg_op = 'UPDATE' then
    select jsonb_object_agg(n.key, jsonb_build_object('avant', o.value, 'apres', n.value)) into diff
      from jsonb_each(to_jsonb(new)) n join jsonb_each(to_jsonb(old)) o using (key)
      where n.value is distinct from o.value and n.key not in ('updated_at', 'last_updated', 'current_balance');
    if diff is null then return new; end if;
  else
    diff := to_jsonb(new);
  end if;
  insert into finance_audit_log (user_id, user_name, action, entity, entity_id, details)
    values (uid, coalesce(nm, case when uid is null then 'Système' end), case tg_op when 'INSERT' then 'création' else 'modification' end,
            tg_table_name, (to_jsonb(new) ->> 'id'), diff);
  return new;
end $$;

do $$
declare t text;
begin
  foreach t in array array['cash_accounts', 'expenses', 'tax_config', 'commission_config', 'compta_settings', 'provisions'] loop
    execute format('drop trigger if exists compta_audit on public.%I', t);
    execute format('create trigger compta_audit after insert or update on public.%I for each row execute function public.compta_audit_trg()', t);
  end loop;
end $$;
-- mouvements manuels et rapprochements : journalisés dans les fonctions (les imports automatiques seraient trop bavards)

-- solde courant des comptes, tenu à jour à chaque mouvement
create or replace function public.compta_account_balance(_acc uuid) returns integer
language sql stable security definer set search_path = public as $$
  select (a.opening_balance + coalesce((select sum(case when m.direction = 'in' then m.amount else -m.amount end)
      from cash_movements m where m.account_id = a.id and m.cancelled_at is null
        and (m.date at time zone 'Africa/Douala')::date >= a.opening_date), 0))::int
  from cash_accounts a where a.id = _acc
$$;

create or replace function public.compta_balance_trg() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_table_name = 'cash_movements' then
    update cash_accounts set current_balance = compta_account_balance(id), last_updated = now() where id in (new.account_id, case when tg_op = 'UPDATE' then old.account_id end);
  else
    update cash_accounts set current_balance = compta_account_balance(id) where id = new.id and current_balance is distinct from compta_account_balance(new.id);
  end if;
  return null;
end $$;
drop trigger if exists compta_balance on public.cash_movements;
create trigger compta_balance after insert or update on public.cash_movements for each row execute function public.compta_balance_trg();
drop trigger if exists compta_balance_acc on public.cash_accounts;
create trigger compta_balance_acc after insert or update of opening_balance, opening_date on public.cash_accounts for each row execute function public.compta_balance_trg();
