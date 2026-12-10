-- ════════════════════════════════════════════════════════════════════
-- Comptabilité / Pilotage — couche de calcul (fonctions internes).
-- Règle d'or : le volume des ventes (GMV) n'est JAMAIS un revenu Amachia.
-- ════════════════════════════════════════════════════════════════════

create or replace function public.compta_tax(_d date default current_date) returns public.tax_config
language sql stable security definer set search_path = public as $$
  select * from tax_config where effective_from <= _d order by effective_from desc, created_at desc limit 1
$$;
create or replace function public.compta_fees(_d date default current_date) returns public.commission_config
language sql stable security definer set search_path = public as $$
  select * from commission_config where effective_from <= _d order by effective_from desc, created_at desc limit 1
$$;
create or replace function public.compta_local(_t timestamptz) returns date
language sql immutable as $$ select (_t at time zone 'Africa/Douala')::date $$;

-- Arrondi selon les paramètres fiscaux
create or replace function public.compta_round(_v numeric, _mode text) returns bigint
language sql immutable as $$
  select case _mode when 'dizaine' then round(_v / 10) * 10 when 'centaine' then round(_v / 100) * 100 else round(_v) end::bigint
$$;

-- Occurrences des dépenses dans [_from, _to[ (dates locales) : une dépense récurrente se répète seule.
create or replace function public.compta_expense_occ(_from date, _to date)
returns table (expense_id uuid, occ_date date, category text, label text, amount integer, vat_amount integer, recurring boolean, period text, account_id uuid)
language sql stable security definer set search_path = public as $$
  select e.id, g::date, e.category, e.label, e.amount, e.vat_amount, e.recurring, e.period, e.account_id
  from expenses e
  cross join lateral generate_series(e.date::timestamp,
      (case when e.recurring and e.period <> 'ponctuel' then least(coalesce(e.end_date, _to - 1), _to - 1) else e.date end)::timestamp,
      (case e.period when 'trimestriel' then interval '3 months' when 'annuel' then interval '1 year' else interval '1 month' end)) g
  where e.archived_at is null and g::date >= _from and g::date < _to
$$;

-- Charges fixes mensuelles (burn) en vigueur à une date
create or replace function public.compta_burn(_d date default current_date) returns bigint
language sql stable security definer set search_path = public as $$
  select coalesce(sum(round(e.amount::numeric / case e.period when 'trimestriel' then 3 when 'annuel' then 12 else 1 end)), 0)::bigint
  from expenses e where e.archived_at is null and e.recurring and e.period <> 'ponctuel' and e.date <= _d and (e.end_date is null or e.end_date >= _d)
$$;

-- ───────── Indicateurs de flux sur une période [_from, _to[ ─────────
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
  exp_ttc bigint; exp_vat bigint; exp_count int;
  vat_coll bigint; vat_net bigint; c_ht bigint; s_ht bigint; d_ht bigint; p_ht bigint;
  revenue bigint; direct bigint; gross bigint; charges bigint; result bigint; billed_ht bigint; tax_prov bigint;
  sellers_active int; customers int; repeat_customers int;
  cash_in bigint; cash_out bigint;
begin
  r := case when t.vat_applies then t.vat_rate / 100 else 0 end;
  incl := t.prices_include_vat;

  -- activité (commandes créées sur la période)
  select count(*), count(*) filter (where status <> 'Annulée'), count(*) filter (where status = 'Annulée'), count(*) filter (where status = 'Livrée'),
         coalesce(sum(coalesce(total_fcfa, 0) + coalesce(points_used, 0)) filter (where status <> 'Annulée'), 0)
    into o_all, o_valid, o_cancel, o_deliv_created, gmv
    from orders where created_at >= _from and created_at < _to;

  -- revenus reconnus à la livraison (commandes livrées sur la période)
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

  -- remboursements : Amachia perd sa commission sur un produit remboursé (le vendeur supporte le reste)
  select coalesce(sum(rr.amount - return_seller_cost(rr)), 0), coalesce(sum(rr.amount), 0), count(distinct rr.order_id)
    into ref_amachia, ref_total, refunded_orders
    from return_requests rr where rr.status = 'refunded' and rr.solution in ('refund', 'credit') and rr.updated_at >= _from and rr.updated_at < _to;
  select coalesce(sum(amount), 0) into ref_reassign from customer_refunds where status = 'paid' and reassignment_id is not null and paid_at >= _from and paid_at < _to;

  -- dépenses (occurrences dans la période)
  select coalesce(sum(amount), 0), coalesce(sum(vat_amount), 0), count(*) into exp_ttc, exp_vat, exp_count from compta_expense_occ(lf, lt);

  -- TVA collectée sur ce qu'Amachia facture (commission, frais de service, livraison, Prime)
  if incl then
    c_ht := commission - round(commission * r / (1 + r)); s_ht := service_fee - round(service_fee * r / (1 + r));
    d_ht := delivery_billed - round(delivery_billed * r / (1 + r)); p_ht := prime - round(prime * r / (1 + r));
  else
    c_ht := commission; s_ht := service_fee; d_ht := delivery_billed; p_ht := prime;
  end if;
  vat_coll := (commission + service_fee + delivery_billed + prime - c_ht - s_ht - d_ht - p_ht);
  if not incl then vat_coll := round((commission + service_fee + delivery_billed + prime) * r); end if;
  vat_net := vat_coll - case when t.vat_applies then exp_vat else 0 end;

  billed_ht := c_ht + s_ht + d_ht + p_ht;
  revenue := c_ht + s_ht + (d_ht - courier_cost) + p_ht + penalties;          -- revenu net Amachia (HT)
  direct := pay_fees + ref_amachia + ref_reassign + cc_cost + platform_disc + points;  -- coûts directs
  gross := revenue - direct;
  charges := exp_ttc - case when t.vat_applies then exp_vat else 0 end;          -- charges HT
  result := gross - charges;
  tax_prov := greatest(0, greatest(round(result * t.income_tax_rate / 100), round(billed_ht * t.min_tax_rate / 100)));

  -- marketplace
  select count(distinct i.seller_id) into sellers_active from order_items i join orders o on o.id = i.order_id
    where o.created_at >= _from and o.created_at < _to and o.status <> 'Annulée';
  with c as (select distinct coalesce(user_id::text, right(regexp_replace(coalesce(contact_phone, ''), '\D', '', 'g'), 9)) k
             from orders where created_at >= _from and created_at < _to and status <> 'Annulée')
  select count(*), count(*) filter (where exists (select 1 from orders o2 where o2.status <> 'Annulée' and o2.created_at < _from
        and coalesce(o2.user_id::text, right(regexp_replace(coalesce(o2.contact_phone, ''), '\D', '', 'g'), 9)) = c.k))
    into customers, repeat_customers from c where k <> '';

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
    'gross_margin', gross, 'expenses_ttc', exp_ttc, 'expenses_vat', exp_vat, 'expenses_count', exp_count, 'charges', charges,
    'net_result', result, 'net_margin_pct', case when revenue > 0 then round(100.0 * result / revenue, 1) end,
    'breakeven', case when revenue > 0 and gross > 0 then round(charges::numeric * revenue / gross) end,
    'vat_rate', case when t.vat_applies then t.vat_rate else 0 end, 'vat_collected', vat_coll, 'vat_deductible', case when t.vat_applies then exp_vat else 0 end, 'vat_net', vat_net,
    'tax_rate', t.income_tax_rate, 'min_tax_rate', t.min_tax_rate, 'tax_provision', tax_prov,
    'sellers_active', sellers_active, 'customers', customers, 'repeat_customers', repeat_customers,
    'repeat_rate', case when customers > 0 then round(100.0 * repeat_customers / customers, 1) end,
    'cash_in', cash_in, 'cash_out', cash_out, 'cash_flow', cash_in - cash_out
  );
end $$;

-- ───────── Encaissements en transit chez les livreurs (méthode FIFO) ─────────
create or replace function public.compta_cod() returns table (courier_id uuid, name text, outstanding bigint, oldest timestamptz, last_receipt timestamptz, deliveries int)
language sql stable security definer set search_path = public as $$
  with d as (
    select d.courier_id, d.delivered_at, coalesce(d.cash_collected, 0) cash,
           sum(coalesce(d.cash_collected, 0)) over (partition by d.courier_id order by d.delivered_at, d.id) cum
    from deliveries d where d.status = 'delivered' and d.courier_id is not null and coalesce(d.cash_collected, 0) > 0),
  r as (select courier_id, sum(amount) rec, max(received_at) last_at from courier_cash_receipts group by courier_id)
  select c.id, c.full_name,
         greatest(0, coalesce((select max(cum) from d where d.courier_id = c.id), 0) - coalesce(r.rec, 0))::bigint,
         (select min(d.delivered_at) from d where d.courier_id = c.id and d.cum > coalesce(r.rec, 0)),
         r.last_at,
         (select count(*)::int from d where d.courier_id = c.id and d.cum > coalesce(r.rec, 0))
  from couriers c left join r on r.courier_id = c.id
  where coalesce((select max(cum) from d where d.courier_id = c.id), 0) - coalesce(r.rec, 0) > 0
$$;

-- ───────── Choix du compte de trésorerie selon un moyen de paiement ─────────
create or replace function public.compta_pick_account(_hint text) returns uuid
language sql stable security definer set search_path = public as $$
  select id from cash_accounts where is_active and type = case
      when _hint ilike '%orange%' then 'orange_money'
      when _hint ilike '%mtn%' or _hint ilike '%momo%' then 'mtn_momo'
      when _hint ilike '%campay%' then 'campay'
      when _hint ilike '%banque%' or _hint ilike '%bank%' or _hint ilike '%virement%' then 'banque'
      else 'caisse' end
  order by created_at limit 1
$$;

-- ───────── Import automatique des flux existants vers les mouvements de trésorerie ─────────
-- Idempotent (source + id). Seules les opérations datées après l'ouverture du compte sont reprises
-- (le solde d'ouverture contient déjà le passé). Retourne le nombre d'opérations sans compte correspondant.
create or replace function public.compta_sync_movements() returns integer
language plpgsql security definer set search_path = public as $$
declare missing int := 0;
begin
  if not exists (select 1 from cash_accounts where is_active) then return null; end if;

  with src as (
    select 'courier_cash'::text s, r.id sid, r.received_at dt, 'in'::text dir, r.amount amt, 'Cash remis par un livreur' motif, 'encaissement_livreur' cat, null::uuid oid, coalesce(r.method, 'cash') hint from courier_cash_receipts r where r.amount > 0
    union all select 'seller_withdrawal', w.id, coalesce(w.processed_at, w.created_at), 'out', w.amount, 'Paiement vendeur', 'paiement_vendeur', null, coalesce(w.method ->> 'kind', '') from seller_withdrawals w where w.status = 'paid'
    union all select 'courier_payout', p.id, p.paid_at, 'out', p.amount, 'Paiement livreur', 'paiement_livreur', null, coalesce(p.method, 'cash') from courier_payouts p where p.amount > 0
    union all select 'callcenter_payout', p.id, p.paid_at, 'out', p.amount_fcfa, 'Paiement agent Calling Center', 'calling_center', null, coalesce(p.method, 'cash') from callcenter_payouts p where p.amount_fcfa > 0
    union all select 'customer_refund', f.id, f.paid_at, 'out', f.amount, 'Remboursement client', 'remboursement', f.order_id, coalesce(f.method, '') from customer_refunds f where f.status = 'paid' and f.paid_at is not null
    union all select 'prime', s.id, s.created_at, 'in', s.amount_paid, 'Abonnement Prime', 'prime', null, coalesce(s.payment_method, '') from prime_subscriptions s where coalesce(s.amount_paid, 0) > 0
    union all select 'expense', md5(x.expense_id::text || x.occ_date::text)::uuid, (x.occ_date::timestamp at time zone 'Africa/Douala') + interval '12 hours', 'out', x.amount, 'Dépense : ' || x.label, 'depense', null, '' from compta_expense_occ(date '2020-01-01', current_date + 1) x where x.account_id is not null
  ), src2 as (
    select src.*, case when src.s = 'expense' then (select account_id from expenses e where md5(e.id::text || (src.dt at time zone 'Africa/Douala')::date::text)::uuid = src.sid limit 1) else compta_pick_account(src.hint) end acc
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

-- ───────── Rapprochement automatique paiements ↔ commandes ─────────
create or replace function public.compta_reconcile() returns jsonb
language plpgsql security definer set search_path = public as $$
declare rec record; o record; n_match int := 0; n_unpaid int := 0; kw text;
begin
  for rec in select * from reconciliation_records where status in ('pending', 'orphan_payment', 'amount_mismatch') and external_ref is not null and auto loop
    kw := case rec.source when 'orange_money' then '%orange%' when 'mtn_momo' then '%m%mo%' else '%' end;
    select x.* into o from orders x
      where x.status <> 'Annulée' and coalesce(x.payment_method, '') ilike kw
        and not exists (select 1 from reconciliation_records z where z.order_id = x.id and z.id <> rec.id and z.status in ('matched', 'resolved', 'amount_mismatch') and z.external_ref is not null)
        and ((rec.label is not null and position(upper(x.order_number) in upper(rec.label)) > 0)
          or (rec.payer_phone is not null and right(regexp_replace(coalesce(x.payment_phone, x.contact_phone, ''), '\D', '', 'g'), 9) = right(regexp_replace(rec.payer_phone, '\D', '', 'g'), 9)
              and abs(extract(epoch from (x.created_at - coalesce(rec.paid_at, x.created_at)))) < 3 * 86400))
      order by (x.total_fcfa = rec.amount) desc, abs(extract(epoch from (x.created_at - coalesce(rec.paid_at, x.created_at)))) limit 1;
    if found then
      update reconciliation_records set order_id = o.id, expected_amount = o.total_fcfa,
        status = case when o.total_fcfa = rec.amount then 'matched' else 'amount_mismatch' end, updated_at = now() where id = rec.id;
      -- la commande n'est plus « non payée »
      update reconciliation_records set status = 'resolved', resolution_note = 'Versement retrouvé (relevé importé)', resolved_at = now(), updated_at = now()
        where order_id = o.id and external_ref is null and status = 'unpaid_order';
      n_match := n_match + 1;
    else
      update reconciliation_records set status = 'orphan_payment', updated_at = now() where id = rec.id and status <> 'orphan_payment';
    end if;
  end loop;

  -- commandes payées en ligne sans versement, depuis le premier relevé importé de la source
  insert into reconciliation_records (source, order_id, expected_amount, status, paid_at)
  select src, x.id, x.total_fcfa, 'unpaid_order', x.created_at
  from (select distinct source src, case source when 'orange_money' then '%orange%' else '%m%mo%' end kw,
               min(paid_at) over (partition by source) since from reconciliation_records where external_ref is not null and source in ('orange_money', 'mtn_momo')) s
  join orders x on coalesce(x.payment_method, '') ilike s.kw and x.created_at >= s.since and x.created_at < now() - interval '2 hours' and x.status <> 'Annulée'
  where not exists (select 1 from reconciliation_records z where z.order_id = x.id)
  on conflict do nothing;
  get diagnostics n_unpaid = row_count;
  return jsonb_build_object('matched', n_match, 'unpaid_new', n_unpaid);
end $$;

revoke all on function public.compta_tax(date), public.compta_fees(date), public.compta_expense_occ(date, date), public.compta_burn(date),
  public.compta_core(timestamptz, timestamptz), public.compta_cod(), public.compta_pick_account(text), public.compta_sync_movements(),
  public.compta_reconcile(), public.compta_account_balance(uuid) from public, anon, authenticated;
