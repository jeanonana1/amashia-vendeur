-- ════════════════════════════════════════════════════════════════════
-- Comptabilité v2 : immobilisations, emprunts, capitaux propres,
-- cascade complète (VA, EBE/EBITDA, EBIT, résultat financier, IS),
-- CAF, BFR, fonds de roulement, endettement, CAC / LTV, ROI / ROE / ROCE.
-- Migration ADDITIVE : aucune donnée existante n'est supprimée.
-- ════════════════════════════════════════════════════════════════════

-- ───────── Dépenses : catégorie « Impôts & taxes » + canal marketing ─────────
alter table public.expenses drop constraint if exists expenses_category_check;
alter table public.expenses add constraint expenses_category_check
  check (category in ('salaires', 'loyer', 'marketing', 'tech', 'logistique', 'frais_bancaires', 'divers', 'impots_taxes'));
alter table public.expenses add column if not exists channel text;

-- ───────── Tables ─────────
create table if not exists public.assets (
  id uuid primary key default gen_random_uuid(),
  label text not null check (length(trim(label)) > 0),
  category text not null default 'materiel' check (category in ('materiel', 'informatique', 'mobilier', 'vehicule', 'logiciel', 'travaux', 'autre')),
  purchase_date date not null default current_date,
  amount integer not null check (amount > 0),
  useful_life_months integer not null check (useful_life_months between 1 and 600),
  monthly_depreciation integer generated always as (round(amount::numeric / useful_life_months)::int) stored,
  account_id uuid references public.cash_accounts(id) on delete set null,
  supplier text, attachment_url text, note text,
  created_by uuid, created_at timestamptz not null default now(), updated_by uuid, updated_at timestamptz not null default now(),
  archived_at timestamptz, archived_by uuid
);

create table if not exists public.loans (
  id uuid primary key default gen_random_uuid(),
  label text not null check (length(trim(label)) > 0),
  lender text,
  principal integer not null check (principal > 0),
  interest_rate numeric(6,3) not null default 0 check (interest_rate >= 0 and interest_rate < 100),
  start_date date not null default current_date,
  duration_months integer not null check (duration_months between 1 and 600),
  deferral_months integer not null default 0 check (deferral_months >= 0),
  monthly_payment integer,
  account_id uuid references public.cash_accounts(id) on delete set null,
  note text,
  created_by uuid, created_at timestamptz not null default now(), updated_by uuid, updated_at timestamptz not null default now(),
  archived_at timestamptz, archived_by uuid
);

create table if not exists public.equity (
  id uuid primary key default gen_random_uuid(),
  date date not null default current_date,
  contributor text not null check (length(trim(contributor)) > 0),
  kind text not null default 'capital' check (kind in ('capital', 'compte_courant', 'subvention', 'autre')),
  amount integer not null check (amount > 0),
  account_id uuid references public.cash_accounts(id) on delete set null,
  note text,
  created_by uuid, created_at timestamptz not null default now(), updated_by uuid, updated_at timestamptz not null default now(),
  archived_at timestamptz, archived_by uuid
);

do $$
declare t text;
begin
  foreach t in array array['assets', 'loans', 'equity'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon', t);
    execute format('revoke insert, update, delete, truncate on public.%I from authenticated', t);
    execute format('grant select on public.%I to authenticated', t);
    if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = t and policyname = 'compta_read') then
      execute format('create policy compta_read on public.%I for select to authenticated using (public.compta_can_read())', t);
    end if;
    execute format('drop trigger if exists compta_audit on public.%I', t);
    execute format('create trigger compta_audit after insert or update on public.%I for each row execute function public.compta_audit_trg()', t);
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;

-- seuil d'alerte d'endettement
update public.compta_settings set alerts = alerts || '{"gearing_orange": 1, "gearing_red": 2}'::jsonb
  where id = 1 and not (alerts ? 'gearing_orange');

-- ───────── Amortissements (linéaire, au jour près) ─────────
create or replace function public.compta_depreciation(_from date, _to date) returns bigint
language sql stable security definer set search_path = public as $$
  select coalesce(sum(round(a.amount::numeric
      * greatest(0, least(_to, (a.purchase_date + make_interval(months => a.useful_life_months))::date) - greatest(_from, a.purchase_date))
      / greatest(1, (a.purchase_date + make_interval(months => a.useful_life_months))::date - a.purchase_date))), 0)::bigint
  from assets a where a.archived_at is null
$$;
-- valeur nette comptable à une date
create or replace function public.compta_assets_net(_d date default current_date) returns bigint
language sql stable security definer set search_path = public as $$
  select coalesce(sum(a.amount), 0)::bigint - compta_depreciation(date '1900-01-01', _d + 1)
  from assets a where a.archived_at is null and a.purchase_date <= _d
$$;

-- ───────── Échéancier d'un emprunt (annuités constantes, différé possible) ─────────
create or replace function public.compta_loan_schedule(_loan uuid)
returns table (k int, due_date date, payment bigint, interest bigint, principal bigint, remaining bigint)
language plpgsql stable security definer set search_path = public as $$
declare l loans; r numeric; n int; pay numeric; rem numeric; i int; it numeric; pr numeric;
begin
  select * into l from loans where id = _loan;
  if l.id is null then return; end if;
  r := l.interest_rate / 1200; rem := l.principal; n := l.duration_months - l.deferral_months;
  if n < 1 then n := 1; end if;
  pay := coalesce(l.monthly_payment, case when r = 0 then rem / n else rem * r / (1 - power(1 + r, -n)) end);
  for i in 1 .. l.duration_months loop
    it := round(rem * r);
    if i <= l.deferral_months then pr := 0; else pr := least(rem, round(pay - it)); end if;
    if i = l.duration_months then pr := rem; end if;
    rem := rem - pr;
    k := i; due_date := (l.start_date + make_interval(months => i))::date; payment := (it + pr)::bigint; interest := it::bigint; principal := pr::bigint; remaining := rem::bigint;
    return next;
    exit when rem <= 0;
  end loop;
end $$;

create or replace function public.compta_interest(_from date, _to date) returns bigint
language sql stable security definer set search_path = public as $$
  select coalesce(sum(s.interest), 0)::bigint from loans l cross join lateral compta_loan_schedule(l.id) s
  where l.archived_at is null and s.due_date >= _from and s.due_date < _to
$$;
create or replace function public.compta_loans_remaining(_d date default current_date) returns bigint
language sql stable security definer set search_path = public as $$
  select coalesce(sum(coalesce((select s.remaining from compta_loan_schedule(l.id) s where s.due_date <= _d order by s.k desc limit 1), l.principal)), 0)::bigint
  from loans l where l.archived_at is null and l.start_date <= _d
$$;

-- ───────── Indicateurs de flux (cascade complète) ─────────
create or replace function public.compta_core(_from timestamptz, _to timestamptz) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  t tax_config := compta_tax(compta_local(_to - interval '1 second'));
  f commission_config := compta_fees(compta_local(_to - interval '1 second'));
  r numeric; incl boolean;
  lf date := compta_local(_from); lt date := compta_local(_to);
  o_all int; o_valid int; o_cancel int; o_deliv_created int; gmv bigint;
  d_count int; commission bigint; sales_net bigint; platform_disc bigint; delivery_billed bigint; agency_pass bigint;
  courier_cost bigint; points bigint; cc_cost bigint; pay_fees bigint; service_fee bigint;
  prime bigint; prime_count int; penalties bigint;
  ref_amachia bigint; ref_total bigint; ref_reassign bigint; refunded_orders int;
  exp_ttc bigint; exp_vat bigint; exp_count int; ext bigint; pers bigint; taxes bigint; mkt bigint;
  vat_coll bigint; vat_net bigint; c_ht bigint; s_ht bigint; d_ht bigint; p_ht bigint;
  revenue bigint; direct bigint; gross bigint; charges bigint; va bigint; ebitda bigint; dep bigint; ebit bigint;
  interest bigint; ebt bigint; billed_ht bigint; is_tax bigint; net bigint;
  sellers_active int; customers int; repeat_customers int; new_customers int; ltv numeric;
  cash_in bigint; cash_out bigint; vat_on boolean;
begin
  r := case when t.vat_applies then t.vat_rate / 100 else 0 end;
  incl := t.prices_include_vat; vat_on := t.vat_applies;

  select count(*), count(*) filter (where status <> 'Annulée'), count(*) filter (where status = 'Annulée'), count(*) filter (where status = 'Livrée'),
         coalesce(sum(coalesce(total_fcfa, 0) + coalesce(points_used, 0)) filter (where status <> 'Annulée'), 0)
    into o_all, o_valid, o_cancel, o_deliv_created, gmv
    from orders where created_at >= _from and created_at < _to;

  with od as (select * from orders where status = 'Livrée' and delivered_at >= _from and delivered_at < _to),
  it as (select i.* from order_items i join od on od.id = i.order_id where not coalesce(i.superseded, false) and coalesce(i.seller_status, '') <> 'cancelled')
  select (select count(*) from od),
         coalesce((select sum(item_commission(unit_price_fcfa, quantity, discount_fcfa, commission_pct)) from it), 0),
         coalesce((select sum(item_net(unit_price_fcfa, quantity, discount_fcfa)) from it), 0),
         coalesce((select sum(coalesce(platform_discount_fcfa, 0)) from it), 0),
         coalesce((select sum(greatest(0, coalesce(shipping_fee_fcfa, 0) - coalesce(agency_fee_fcfa, 0))) from od), 0),
         coalesce((select sum(coalesce(agency_fee_fcfa, 0)) from od), 0),
         coalesce((select sum(coalesce(d.courier_pay, 0)) from deliveries d join od on od.id = d.order_id where d.status = 'delivered'), 0),
         coalesce((select sum(coalesce(points_used, 0)) from od), 0),
         coalesce((select sum(callcenter_commission(od) + callcenter_confirm_bonus(od)) from od), 0),
         coalesce((select sum(round(coalesce(total_fcfa, 0) * case
              when payment_method ilike '%orange%' then f.payment_fee_om_pct
              when payment_method ilike '%mtn%' or payment_method ilike '%momo%' then f.payment_fee_momo_pct
              when payment_method ilike '%livraison%' then f.cod_fee_pct else 0 end / 100)) from od), 0)
    into d_count, commission, sales_net, platform_disc, delivery_billed, agency_pass, courier_cost, points, cc_cost, pay_fees;
  service_fee := round(sales_net * f.service_fee_pct / 100);

  select coalesce(sum(coalesce(amount_paid, 0)), 0), count(*) filter (where coalesce(amount_paid, 0) > 0)
    into prime, prime_count from prime_subscriptions where created_at >= _from and created_at < _to;
  select coalesce(sum(amount), 0) into penalties from vendor_penalties where status = 'active' and created_at >= _from and created_at < _to;

  select coalesce(sum(rr.amount - return_seller_cost(rr)), 0), coalesce(sum(rr.amount), 0), count(distinct rr.order_id)
    into ref_amachia, ref_total, refunded_orders
    from return_requests rr where rr.status = 'refunded' and rr.solution in ('refund', 'credit') and rr.updated_at >= _from and rr.updated_at < _to;
  select coalesce(sum(amount), 0) into ref_reassign from customer_refunds where status = 'paid' and reassignment_id is not null and paid_at >= _from and paid_at < _to;

  -- dépenses HT, classées pour la cascade
  select coalesce(sum(amount), 0), coalesce(sum(vat_amount), 0), count(*),
         coalesce(sum(amount - case when vat_on then vat_amount else 0 end) filter (where category not in ('salaires', 'impots_taxes')), 0),
         coalesce(sum(amount - case when vat_on then vat_amount else 0 end) filter (where category = 'salaires'), 0),
         coalesce(sum(amount - case when vat_on then vat_amount else 0 end) filter (where category = 'impots_taxes'), 0),
         coalesce(sum(amount - case when vat_on then vat_amount else 0 end) filter (where category = 'marketing'), 0)
    into exp_ttc, exp_vat, exp_count, ext, pers, taxes, mkt
    from compta_expense_occ(lf, lt);

  if incl then
    c_ht := commission - round(commission * r / (1 + r)); s_ht := service_fee - round(service_fee * r / (1 + r));
    d_ht := delivery_billed - round(delivery_billed * r / (1 + r)); p_ht := prime - round(prime * r / (1 + r));
    vat_coll := (commission + service_fee + delivery_billed + prime - c_ht - s_ht - d_ht - p_ht);
  else
    c_ht := commission; s_ht := service_fee; d_ht := delivery_billed; p_ht := prime;
    vat_coll := round((commission + service_fee + delivery_billed + prime) * r);
  end if;
  vat_net := vat_coll - case when vat_on then exp_vat else 0 end;

  billed_ht := c_ht + s_ht + d_ht + p_ht;
  revenue := c_ht + s_ht + (d_ht - courier_cost) + p_ht + penalties;                  -- CA Amachia (HT)
  direct := pay_fees + ref_amachia + ref_reassign + cc_cost + platform_disc + points;  -- coûts directs
  gross := revenue - direct;                                                           -- marge brute
  va := gross - ext;                                                                   -- valeur ajoutée
  ebitda := va - pers - taxes;                                                         -- EBE / EBITDA
  dep := compta_depreciation(lf, lt);                                                  -- amortissements
  ebit := ebitda - dep;                                                                -- résultat d'exploitation
  interest := compta_interest(lf, lt);                                                 -- charges financières
  ebt := ebit - interest;                                                              -- résultat avant impôt
  charges := ext + pers + taxes;
  is_tax := greatest(0, greatest(round(ebt * t.income_tax_rate / 100), round(billed_ht * t.min_tax_rate / 100)));
  net := ebt - is_tax;                                                                 -- résultat net

  select count(distinct i.seller_id) into sellers_active from order_items i join orders o on o.id = i.order_id
    where o.created_at >= _from and o.created_at < _to and o.status <> 'Annulée';
  with c as (select distinct coalesce(user_id::text, right(regexp_replace(coalesce(contact_phone, ''), '\D', '', 'g'), 9)) k
             from orders where created_at >= _from and created_at < _to and status <> 'Annulée')
  select count(*), count(*) filter (where exists (select 1 from orders o2 where o2.status <> 'Annulée' and o2.created_at < _from
        and coalesce(o2.user_id::text, right(regexp_replace(coalesce(o2.contact_phone, ''), '\D', '', 'g'), 9)) = c.k))
    into customers, repeat_customers from c where k <> '';
  new_customers := customers - repeat_customers;

  -- valeur vie client : ce qu'Amachia gagne (commission HT + marge livraison) par client, depuis le début
  select case when count(distinct ck) > 0 then sum(gain) / count(distinct ck) end into ltv from (
    select coalesce(o.user_id::text, right(regexp_replace(coalesce(o.contact_phone, ''), '\D', '', 'g'), 9)) ck,
           (select coalesce(sum(item_commission(i.unit_price_fcfa, i.quantity, i.discount_fcfa, i.commission_pct)), 0) from order_items i
              where i.order_id = o.id and not coalesce(i.superseded, false) and coalesce(i.seller_status, '') <> 'cancelled') / (1 + r) gain
    from orders o where o.status = 'Livrée' and o.delivered_at < _to) x where ck <> '';

  select coalesce(sum(amount) filter (where direction = 'in'), 0), coalesce(sum(amount) filter (where direction = 'out'), 0)
    into cash_in, cash_out from cash_movements where cancelled_at is null and date >= _from and date < _to;

  return jsonb_build_object(
    'orders', o_all, 'orders_valid', o_valid, 'orders_cancelled', o_cancel, 'orders_delivered_created', o_deliv_created,
    'gmv', gmv, 'aov', case when o_valid > 0 then round(gmv::numeric / o_valid) end,
    'success_rate', case when o_deliv_created + o_cancel > 0 then round(100.0 * greatest(0, o_deliv_created - refunded_orders) / (o_deliv_created + o_cancel), 1) end,
    'delivered', d_count, 'sales_net', sales_net,
    'commission', commission, 'commission_ht', c_ht, 'service_fee', service_fee, 'service_ht', s_ht,
    'delivery_billed', delivery_billed, 'delivery_ht', d_ht, 'courier_cost', courier_cost, 'delivery_margin', d_ht - courier_cost, 'agency_pass', agency_pass,
    'prime', prime, 'prime_ht', p_ht, 'prime_count', prime_count, 'penalties', penalties,
    'revenue', revenue, 'billed_ht', billed_ht
  ) || jsonb_build_object(
    'payment_fees', pay_fees, 'refunds_amachia', ref_amachia + ref_reassign, 'refunds_total', ref_total + ref_reassign,
    'cc_cost', cc_cost, 'platform_discounts', platform_disc, 'points', points, 'direct_costs', direct,
    'gross_margin', gross, 'external_costs', ext, 'value_added', va, 'personnel', pers, 'taxes_duties', taxes,
    'ebitda', ebitda, 'ebitda_margin', case when revenue > 0 then round(100.0 * ebitda / revenue, 1) end,
    'depreciation', dep, 'ebit', ebit, 'interest', interest, 'financial_result', -interest, 'ebt', ebt,
    'income_tax', is_tax, 'net_result', net, 'net_margin_pct', case when revenue > 0 then round(100.0 * net / revenue, 1) end,
    'caf', net + dep
  ) || jsonb_build_object(
    'expenses_ttc', exp_ttc, 'expenses_vat', exp_vat, 'expenses_count', exp_count, 'charges', charges, 'marketing', mkt,
    'breakeven', case when revenue > 0 and gross > 0 then round((charges + dep + interest)::numeric * revenue / gross) end,
    'vat_rate', case when vat_on then t.vat_rate else 0 end, 'vat_collected', vat_coll, 'vat_deductible', case when vat_on then exp_vat else 0 end, 'vat_net', vat_net,
    'tax_rate', t.income_tax_rate, 'min_tax_rate', t.min_tax_rate, 'tax_provision', is_tax,
    'sellers_active', sellers_active, 'customers', customers, 'repeat_customers', repeat_customers, 'new_customers', new_customers,
    'repeat_rate', case when customers > 0 then round(100.0 * repeat_customers / customers, 1) end,
    'cac', case when new_customers > 0 and mkt > 0 then round(mkt::numeric / new_customers) end, 'ltv', round(ltv),
    'cash_in', cash_in, 'cash_out', cash_out, 'cash_flow', cash_in - cash_out,
    'days', greatest(1, lt - lf)
  );
end $$;

-- ───────── Bilan vivant : ajout FR / BFR / endettement / capitaux ─────────
create or replace function public.compta_stock() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  t tax_config := compta_tax(current_date);
  y timestamptz := (date_trunc('year', now() at time zone 'Africa/Douala')) at time zone 'Africa/Douala';
  m timestamptz := (date_trunc('month', now() at time zone 'Africa/Douala')) at time zone 'Africa/Douala';
  has_acc boolean := exists (select 1 from cash_accounts where is_active);
  allc jsonb := compta_core('2020-01-01'::timestamptz, now());
  cash bigint; sellers bigint; pend_w bigint; neg int; cod bigint; cod_old timestamptz; cod_n int;
  ref_pend bigint; disputes int; prepaid bigint; vat_paid bigint; vat_month bigint; vat_due bigint;
  tax_ytd bigint; tax_prov bigint; prov_open bigint; burn bigint; passage bigint; net bigint; due date;
  eq bigint; loans_rem bigint; assets_net bigint; retained bigint; fr bigint; bfr bigint;
begin
  select sum(current_balance) into cash from cash_accounts where is_active;
  select coalesce(sum(greatest(seller_available_balance(id), 0)), 0), count(*) filter (where seller_available_balance(id) < 0) into sellers, neg from sellers;
  select coalesce(sum(amount), 0) into pend_w from seller_withdrawals where status = 'pending';
  select coalesce(sum(outstanding), 0), min(oldest), count(*) into cod, cod_old, cod_n from compta_cod();
  select coalesce((select sum(amount) from customer_refunds where status = 'pending'), 0)
       + coalesce((select sum(amount) from return_requests where status in ('accepted', 'received') and solution in ('refund', 'credit')), 0),
         (select count(*) from return_requests where status in ('requested', 'accepted', 'received'))
    into ref_pend, disputes;
  select coalesce(sum(total_fcfa), 0) into prepaid from orders where status not in ('Livrée', 'Annulée') and payment_method not ilike '%livraison%';
  select coalesce(sum(coalesce(adjusted_amount, computed_amount)), 0) into vat_paid from provisions where kind = 'tva' and status = 'reversee';
  vat_due := greatest((allc ->> 'vat_net')::bigint - vat_paid, 0);
  vat_month := (compta_core(m, now()) ->> 'vat_net')::bigint;
  tax_ytd := (compta_core(y, now()) ->> 'income_tax')::bigint;
  select coalesce(sum(coalesce(adjusted_amount, computed_amount)), 0) into tax_prov from provisions where kind = 'impot' and status <> 'annulee' and period_end >= y::date;
  select coalesce(sum(coalesce(adjusted_amount, computed_amount)), 0) into prov_open from provisions where status = 'ouverte';
  burn := compta_burn(current_date);
  passage := (sellers + pend_w) + vat_due + ref_pend;
  net := case when has_acc then cash - passage end;
  due := (date_trunc('month', current_date) + interval '1 month')::date + (t.vat_due_day - 1);
  -- structure financière
  select coalesce(sum(amount), 0) into eq from equity where archived_at is null;
  loans_rem := compta_loans_remaining(current_date);
  assets_net := compta_assets_net(current_date);
  retained := (allc ->> 'net_result')::bigint;
  fr := eq + loans_rem + retained - assets_net;            -- ressources stables − emplois stables
  bfr := cod - passage;                                      -- à recevoir − dettes d'exploitation (souvent négatif pour une place de marché)
  return jsonb_build_object(
    'has_accounts', has_acc, 'cash_total', case when has_acc then cash end,
    'accounts', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'type', type, 'balance', current_balance, 'source', source, 'last_updated', last_updated) order by created_at), '[]') from cash_accounts where is_active),
    'sellers_due', sellers + pend_w, 'sellers_balance', sellers, 'withdrawals_pending', pend_w, 'sellers_negative', neg,
    'cod_total', cod, 'cod_oldest', cod_old, 'cod_couriers', cod_n,
    'refunds_pending', ref_pend, 'disputes_open', disputes, 'prepaid_undelivered', prepaid,
    'vat_due', vat_due, 'vat_month', vat_month, 'vat_due_date', due,
    'tax_ytd', tax_ytd, 'tax_provisioned', tax_prov, 'provisions_open', prov_open,
    'passage', passage, 'net_cash', net, 'burn', burn,
    'runway', case when has_acc and burn > 0 then round(net::numeric / burn, 1) end,
    'equity', eq, 'loans_remaining', loans_rem, 'assets_net', assets_net, 'retained', retained,
    'fr', fr, 'bfr', bfr, 'fr_minus_bfr', fr - bfr,
    'has_structure', eq > 0 or loans_rem > 0 or assets_net > 0,
    'gearing', case when eq > 0 then round(loans_rem::numeric / eq, 2) end,
    'roi', case when eq > 0 then round(100.0 * retained / eq, 1) end,
    'anomalies', (select count(*) from compta_anomalies()),
    'recon', (select jsonb_build_object('total', count(*), 'ok', count(*) filter (where status in ('matched', 'resolved')),
        'open', count(*) filter (where status in ('orphan_payment', 'unpaid_order', 'amount_mismatch', 'pending')),
        'rate', case when count(*) > 0 then round(100.0 * count(*) filter (where status in ('matched', 'resolved')) / count(*), 1) end) from reconciliation_records),
    'alerts', (select alerts from compta_settings where id = 1)
  );
end $$;

-- ───────── Trésorerie : achats d'immobilisations, emprunts et apports repris automatiquement ─────────
create or replace function public.compta_sync_movements() returns integer
language plpgsql security definer set search_path = public as $$
declare missing int := 0;
begin
  if not exists (select 1 from cash_accounts where is_active) then return null; end if;

  with src as (
    select 'courier_cash'::text s, r.id sid, r.received_at dt, 'in'::text dir, r.amount amt, 'Cash remis par un livreur' motif, 'encaissement_livreur' cat, null::uuid oid, coalesce(r.method, 'cash') hint, null::uuid fixed from courier_cash_receipts r where r.amount > 0
    union all select 'seller_withdrawal', w.id, coalesce(w.processed_at, w.created_at), 'out', w.amount, 'Paiement vendeur', 'paiement_vendeur', null, coalesce(w.method ->> 'kind', ''), null from seller_withdrawals w where w.status = 'paid'
    union all select 'courier_payout', p.id, p.paid_at, 'out', p.amount, 'Paiement livreur', 'paiement_livreur', null, coalesce(p.method, 'cash'), null from courier_payouts p where p.amount > 0
    union all select 'callcenter_payout', p.id, p.paid_at, 'out', p.amount_fcfa, 'Paiement agent Calling Center', 'calling_center', null, coalesce(p.method, 'cash'), null from callcenter_payouts p where p.amount_fcfa > 0
    union all select 'customer_refund', f.id, f.paid_at, 'out', f.amount, 'Remboursement client', 'remboursement', f.order_id, coalesce(f.method, ''), null from customer_refunds f where f.status = 'paid' and f.paid_at is not null
    union all select 'prime', s.id, s.created_at, 'in', s.amount_paid, 'Abonnement Prime', 'prime', null, coalesce(s.payment_method, ''), null from prime_subscriptions s where coalesce(s.amount_paid, 0) > 0
    union all select 'expense', md5(x.expense_id::text || x.occ_date::text)::uuid, (x.occ_date::timestamp at time zone 'Africa/Douala') + interval '12 hours', 'out', x.amount, 'Dépense : ' || x.label, 'depense', null, '', x.account_id
      from compta_expense_occ(date '2020-01-01', current_date + 1) x where x.account_id is not null
    union all select 'asset', a.id, (a.purchase_date::timestamp at time zone 'Africa/Douala') + interval '12 hours', 'out', a.amount, 'Investissement : ' || a.label, 'investissement', null, '', a.account_id
      from assets a where a.archived_at is null and a.account_id is not null and a.purchase_date <= current_date
    union all select 'equity', e.id, (e.date::timestamp at time zone 'Africa/Douala') + interval '12 hours', 'in', e.amount, 'Apport : ' || e.contributor, 'apport', null, '', e.account_id
      from equity e where e.archived_at is null and e.account_id is not null and e.date <= current_date
    union all select 'loan', l.id, (l.start_date::timestamp at time zone 'Africa/Douala') + interval '12 hours', 'in', l.principal, 'Emprunt reçu : ' || l.label, 'emprunt', null, '', l.account_id
      from loans l where l.archived_at is null and l.account_id is not null and l.start_date <= current_date
    union all select 'loan_payment', md5(l.id::text || s.k::text)::uuid, (s.due_date::timestamp at time zone 'Africa/Douala') + interval '12 hours', 'out', s.payment, 'Échéance ' || s.k || ' : ' || l.label, 'emprunt', null, '', l.account_id
      from loans l cross join lateral compta_loan_schedule(l.id) s where l.archived_at is null and l.account_id is not null and s.due_date <= current_date and s.payment > 0
  ), src2 as (
    select src.*, coalesce(src.fixed, case when src.s in ('expense', 'asset', 'equity', 'loan', 'loan_payment') then null else compta_pick_account(src.hint) end) acc
    from src where not exists (select 1 from cash_movements m where m.source = src.s and m.source_id = src.sid)
  ), ins as (
    insert into cash_movements (account_id, date, direction, amount, motif, category, linked_order_id, source, source_id)
    select acc, dt, dir, amt, motif, cat, oid, s, sid from src2 join cash_accounts a on a.id = src2.acc
    where compta_local(src2.dt) >= a.opening_date
    on conflict do nothing
    returning 1
  )
  select count(*) into missing from src2 where acc is null and compta_local(dt) >= (select min(opening_date) from cash_accounts where is_active);
  return missing;
end $$;

revoke all on function public.compta_depreciation(date, date), public.compta_assets_net(date), public.compta_loan_schedule(uuid),
  public.compta_interest(date, date), public.compta_loans_remaining(date), public.compta_core(timestamptz, timestamptz),
  public.compta_stock(), public.compta_sync_movements() from public, anon, authenticated;
