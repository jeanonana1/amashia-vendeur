-- ════════════════════════════════════════════════════════════════════
-- Comptabilité / Pilotage — fonctions admin (section « comptabilite »).
-- Chaque fonction passe par admin_guard (rôle admin, double authentification, verrou 1 h).
-- ════════════════════════════════════════════════════════════════════

create or replace function public.compta_log(_action text, _entity text, _id text, _details jsonb default null) returns void
language sql security definer set search_path = public as $$
  insert into finance_audit_log (user_id, user_name, action, entity, entity_id, details)
  values (auth.uid(), (select full_name from admin_staff where user_id = auth.uid()), _action, _entity, _id, _details)
$$;
revoke all on function public.compta_log(text, text, text, jsonb) from public, anon, authenticated;

-- ───────── Anomalies (santé des comptes) ─────────
create or replace function public.compta_anomalies()
returns table (kind text, severity text, label text, ref text, amount bigint, at timestamptz)
language sql stable security definer set search_path = public as $$
  select 'solde_vendeur_negatif', 'danger', 'Solde vendeur négatif : ' || s.name, s.id::text, seller_available_balance(s.id)::bigint, null::timestamptz
    from sellers s where seller_available_balance(s.id) < 0
  union all
  select 'commande_doublon', 'warning', 'Commande en double probable (même client, même montant, moins de 10 min)', o.order_number, o.total_fcfa::bigint, o.created_at
    from orders o where o.status <> 'Annulée' and exists (select 1 from orders o2 where o2.id <> o.id and o2.status <> 'Annulée'
      and o2.total_fcfa = o.total_fcfa and o2.created_at between o.created_at - interval '10 minutes' and o.created_at
      and coalesce(o2.user_id::text, o2.contact_phone) = coalesce(o.user_id::text, o.contact_phone)
      and not (o.status = 'Livrée' and o2.status = 'Livrée'))  -- deux commandes livrées = deux achats réels
  union all
  select 'cash_different', 'warning', 'Cash encaissé par le livreur différent du montant de la commande', o.order_number,
         (coalesce(d.cash_collected, 0) - o.total_fcfa)::bigint, d.delivered_at
    from deliveries d join orders o on o.id = d.order_id
    where d.status = 'delivered' and o.payment_method ilike '%livraison%' and d.cash_collected is not null and d.cash_collected <> o.total_fcfa
  union all
  select 'livree_sans_encaissement', 'warning', 'Commande livrée (paiement à la livraison) sans encaissement enregistré', o.order_number, o.total_fcfa::bigint, o.delivered_at
    from orders o where o.status = 'Livrée' and o.payment_method ilike '%livraison%' and o.total_fcfa > 0
      and coalesce(o.shipping_mode, 'amashia') = 'amashia'
      and not exists (select 1 from deliveries d where d.order_id = o.id and d.status = 'delivered' and coalesce(d.cash_collected, 0) > 0)
  union all
  select 'compte_negatif', 'danger', 'Compte de trésorerie négatif : ' || a.name, a.id::text, a.current_balance::bigint, a.last_updated
    from cash_accounts a where a.is_active and a.current_balance < 0
  union all
  select 'depense_sans_justificatif', 'info', 'Dépense de 100 000 FCFA ou plus sans justificatif : ' || e.label, e.id::text, e.amount::bigint, e.created_at
    from expenses e where e.archived_at is null and e.amount >= 100000 and coalesce(e.attachment_url, '') = ''
  union all
  select 'ecart_rapprochement', 'danger', case r.status when 'orphan_payment' then 'Versement sans commande' when 'unpaid_order' then 'Commande payée en ligne sans versement' else 'Montant divergent' end,
         coalesce(r.external_ref, (select order_number from orders where id = r.order_id)), coalesce(r.amount, r.expected_amount)::bigint, coalesce(r.paid_at, r.created_at)
    from reconciliation_records r where r.status in ('orphan_payment', 'unpaid_order', 'amount_mismatch')
$$;
revoke all on function public.compta_anomalies() from public, anon, authenticated;

-- ───────── Bilan « vivant » (situation à l'instant) ─────────
create or replace function public.compta_stock() returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare
  t tax_config := compta_tax(current_date);
  y timestamptz := (date_trunc('year', now() at time zone 'Africa/Douala')) at time zone 'Africa/Douala';
  m timestamptz := (date_trunc('month', now() at time zone 'Africa/Douala')) at time zone 'Africa/Douala';
  has_acc boolean := exists (select 1 from cash_accounts where is_active);
  cash bigint; sellers bigint; pend_w bigint; neg int; cod bigint; cod_old timestamptz; cod_n int;
  ref_pend bigint; disputes int; prepaid bigint; vat_all bigint; vat_paid bigint; vat_month bigint;
  tax_ytd bigint; tax_prov bigint; prov_open bigint; burn bigint; passage bigint; net bigint; due date;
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
  vat_all := (compta_core('2020-01-01'::timestamptz, now()) ->> 'vat_net')::bigint;
  select coalesce(sum(coalesce(adjusted_amount, computed_amount)), 0) into vat_paid from provisions where kind = 'tva' and status = 'reversee';
  vat_month := (compta_core(m, now()) ->> 'vat_net')::bigint;
  tax_ytd := (compta_core(y, now()) ->> 'tax_provision')::bigint;
  select coalesce(sum(coalesce(adjusted_amount, computed_amount)), 0) into tax_prov from provisions where kind = 'impot' and status <> 'annulee' and period_end >= y::date;
  select coalesce(sum(coalesce(adjusted_amount, computed_amount)), 0) into prov_open from provisions where status = 'ouverte';
  burn := compta_burn(current_date);
  passage := (sellers + pend_w) + greatest(vat_all - vat_paid, 0) + ref_pend;
  net := case when has_acc then cash - passage end;
  due := (date_trunc('month', current_date) + interval '1 month')::date + (t.vat_due_day - 1);
  return jsonb_build_object(
    'has_accounts', has_acc, 'cash_total', case when has_acc then cash end,
    'accounts', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'type', type, 'balance', current_balance, 'source', source, 'last_updated', last_updated) order by created_at), '[]') from cash_accounts where is_active),
    'sellers_due', sellers + pend_w, 'sellers_balance', sellers, 'withdrawals_pending', pend_w, 'sellers_negative', neg,
    'cod_total', cod, 'cod_oldest', cod_old, 'cod_couriers', cod_n,
    'refunds_pending', ref_pend, 'disputes_open', disputes, 'prepaid_undelivered', prepaid,
    'vat_due', greatest(vat_all - vat_paid, 0), 'vat_month', vat_month, 'vat_due_date', due,
    'tax_ytd', tax_ytd, 'tax_provisioned', tax_prov, 'provisions_open', prov_open,
    'passage', passage, 'net_cash', net, 'burn', burn,
    'runway', case when has_acc and burn > 0 then round(net::numeric / burn, 1) end,
    'anomalies', (select count(*) from compta_anomalies()),
    'recon', (select jsonb_build_object('total', count(*), 'ok', count(*) filter (where status in ('matched', 'resolved')),
        'open', count(*) filter (where status in ('orphan_payment', 'unpaid_order', 'amount_mismatch', 'pending')),
        'rate', case when count(*) > 0 then round(100.0 * count(*) filter (where status in ('matched', 'resolved')) / count(*), 1) end) from reconciliation_records),
    'alerts', (select alerts from compta_settings where id = 1)
  );
end $$;
revoke all on function public.compta_stock() from public, anon, authenticated;

-- ───────── Tableau de bord ─────────
create or replace function public.admin_compta_dashboard(_from timestamptz, _to timestamptz) returns jsonb
language plpgsql security definer set search_path = public as $$
declare missing int;
begin
  perform admin_guard('admin_compta_dashboard');
  if _to <= _from then raise exception 'Période invalide.'; end if;
  missing := compta_sync_movements();
  return jsonb_build_object('cur', compta_core(_from, _to), 'prev', compta_core(_from - (_to - _from), _from),
    'stock', compta_stock(), 'unassigned', missing, 'generated_at', now());
end $$;

-- ───────── Séries par tranche de temps ─────────
create or replace function public.compta_series(_from timestamptz, _to timestamptz, _unit text default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare u text; b timestamp; out jsonb := '[]'; bs timestamptz; be timestamptz;
begin
  u := coalesce(_unit, case when _to - _from <= interval '35 days' then 'day' when _to - _from <= interval '120 days' then 'week' else 'month' end);
  for b in select generate_series(date_trunc(u, _from at time zone 'Africa/Douala'), (_to - interval '1 second') at time zone 'Africa/Douala', ('1 ' || u)::interval) loop
    bs := greatest(b at time zone 'Africa/Douala', _from);
    be := least((b + ('1 ' || u)::interval) at time zone 'Africa/Douala', _to);
    out := out || jsonb_build_array(jsonb_build_object('d', b::date, 'unit', u) || compta_core(bs, be));
  end loop;
  return out;
end $$;
revoke all on function public.compta_series(timestamptz, timestamptz, text) from public, anon, authenticated;

-- ───────── Projection de trésorerie (90 jours) ─────────
create or replace function public.compta_projection(_days int default 90) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare start bigint; trend numeric; pts jsonb := '[]'; bal numeric; d date; first_neg date; occ bigint;
begin
  if not exists (select 1 from cash_accounts where is_active) then return null; end if;
  select sum(current_balance) into start from cash_accounts where is_active;
  -- tendance : flux net quotidien moyen des 90 derniers jours, hors dépenses (projetées à part)
  select coalesce(sum(case when direction = 'in' then amount else -amount end), 0) / 90.0 into trend
    from cash_movements where cancelled_at is null and category <> 'depense' and date >= now() - interval '90 days';
  bal := start;
  for d in select generate_series(current_date + 1, current_date + _days, interval '1 day')::date loop
    select coalesce(sum(amount), 0) into occ from compta_expense_occ(d, d + 1) where recurring;
    bal := bal + trend - occ;
    if bal < 0 and first_neg is null then first_neg := d; end if;
    pts := pts || jsonb_build_array(jsonb_build_object('d', d, 'v', round(bal), 'out', occ));
  end loop;
  return jsonb_build_object('start', start, 'trend_daily', round(trend), 'points', pts, 'first_negative', first_neg,
    'in30', (pts -> 29 ->> 'v')::bigint, 'in60', (pts -> 59 ->> 'v')::bigint, 'in90', (pts -> 89 ->> 'v')::bigint);
end $$;
revoke all on function public.compta_projection(int) from public, anon, authenticated;

-- ───────── Pages détail ─────────
create or replace function public.admin_compta_detail(_kpi text, _from timestamptz, _to timestamptz) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  res jsonb; y12 timestamptz := (date_trunc('month', now() at time zone 'Africa/Douala') - interval '11 months') at time zone 'Africa/Douala';
  lf date := compta_local(_from); lt date := compta_local(_to);
begin
  perform admin_guard('admin_compta_detail');
  if _to <= _from then raise exception 'Période invalide.'; end if;
  perform compta_sync_movements();
  res := jsonb_build_object('kpi', _kpi, 'cur', compta_core(_from, _to), 'prev', compta_core(_from - (_to - _from), _from), 'stock', compta_stock());

  if _kpi in ('croissance', 'tva') then
    res := res || jsonb_build_object('series', compta_series(y12, now(), 'month'));
  elsif _kpi not in ('vendeurs-dus', 'cod', 'remboursements', 'rapprochement', 'sante', 'charges-fixes', 'journal') then
    res := res || jsonb_build_object('series', compta_series(_from, _to));
  end if;

  if _kpi = 'gmv' then
    res := res || jsonb_build_object(
      'by_category', (select coalesce(jsonb_agg(x order by x.v desc), '[]') from (
          select coalesce(c.name, p.category_slug, 'Sans catégorie') label, sum(item_net(i.unit_price_fcfa, i.quantity, i.discount_fcfa))::bigint v, count(distinct i.order_id) n
          from order_items i join orders o on o.id = i.order_id left join products p on p.id = i.product_id left join categories c on c.slug = p.category_slug
          where o.created_at >= _from and o.created_at < _to and o.status <> 'Annulée' and not coalesce(i.superseded, false)
          group by 1) x),
      'top_sellers', (select coalesce(jsonb_agg(x order by x.v desc), '[]') from (
          select coalesce(s.name, '—') label, sum(item_net(i.unit_price_fcfa, i.quantity, i.discount_fcfa))::bigint v, count(distinct i.order_id) n
          from order_items i join orders o on o.id = i.order_id left join sellers s on s.id = i.seller_id
          where o.created_at >= _from and o.created_at < _to and o.status <> 'Annulée' and not coalesce(i.superseded, false)
          group by 1 order by 2 desc limit 10) x),
      'top_products', (select coalesce(jsonb_agg(x order by x.v desc), '[]') from (
          select i.product_title label, sum(item_net(i.unit_price_fcfa, i.quantity, i.discount_fcfa))::bigint v, sum(i.quantity)::int n
          from order_items i join orders o on o.id = i.order_id
          where o.created_at >= _from and o.created_at < _to and o.status <> 'Annulée' and not coalesce(i.superseded, false)
          group by 1 order by 2 desc limit 10) x));
  elsif _kpi = 'panier-moyen' then
    res := res || jsonb_build_object('distribution', (select coalesce(jsonb_agg(jsonb_build_object('label', b.label, 'n', (
        select count(*) from orders o where o.created_at >= _from and o.created_at < _to and o.status <> 'Annulée'
          and o.total_fcfa + coalesce(o.points_used, 0) >= b.lo and o.total_fcfa + coalesce(o.points_used, 0) < b.hi)) order by b.lo), '[]')
      from (values ('< 5 000', 0, 5000), ('5 000 – 15 000', 5000, 15000), ('15 000 – 50 000', 15000, 50000), ('50 000 – 150 000', 50000, 150000), ('150 000 – 500 000', 150000, 500000), ('≥ 500 000', 500000, 2147483647)) b(label, lo, hi)));
  elsif _kpi = 'reussite' then
    res := res || jsonb_build_object('funnel', (select coalesce(jsonb_agg(jsonb_build_object('label', status, 'n', n) order by n desc), '[]')
        from (select status, count(*) n from orders where created_at >= _from and created_at < _to group by 1) x),
      'cancelled', (select coalesce(jsonb_agg(jsonb_build_object('order_number', order_number, 'at', created_at, 'total', total_fcfa, 'payment', payment_method, 'reason', coalesce(admin_status, cc_last_note)) order by created_at desc), '[]')
        from (select * from orders where created_at >= _from and created_at < _to and status = 'Annulée' order by created_at desc limit 100) x));
  elsif _kpi = 'vendeurs-dus' then
    res := res || jsonb_build_object('rows', (select coalesce(jsonb_agg(x order by x.due desc), '[]') from (
        select s.id, s.name, greatest(seller_available_balance(s.id), 0) balance, seller_available_balance(s.id) raw,
               coalesce((select sum(amount) from seller_withdrawals w where w.seller_id = s.id and w.status = 'pending'), 0) pending,
               greatest(seller_available_balance(s.id), 0) + coalesce((select sum(amount) from seller_withdrawals w where w.seller_id = s.id and w.status = 'pending'), 0) due,
               (select max(processed_at) from seller_withdrawals w where w.seller_id = s.id and w.status = 'paid') last_paid,
               (select min(created_at) from seller_withdrawals w where w.seller_id = s.id and w.status = 'pending') pending_since,
               (select min(i.delivered_at) from order_items i where i.seller_id = s.id and i.seller_status = 'delivered'
                  and i.delivered_at > coalesce((select max(processed_at) from seller_withdrawals w where w.seller_id = s.id and w.status = 'paid'), '-infinity')) oldest_unpaid
        from sellers s) x where x.due <> 0 or x.raw < 0));
  elsif _kpi = 'cod' then
    res := res || jsonb_build_object('rows', (select coalesce(jsonb_agg(to_jsonb(c) order by c.outstanding desc), '[]') from compta_cod() c),
      'receipts', (select coalesce(jsonb_agg(jsonb_build_object('courier', cu.full_name, 'amount', r.amount, 'method', r.method, 'at', r.received_at, 'by', (select full_name from admin_staff where user_id = r.received_by)) order by r.received_at desc), '[]')
        from (select * from courier_cash_receipts order by received_at desc limit 50) r left join couriers cu on cu.id = r.courier_id));
  elsif _kpi = 'remboursements' then
    res := res || jsonb_build_object('rows', (select coalesce(jsonb_agg(x order by x.at), '[]') from (
        select 'Remboursement client' kind, o.order_number ref, f.amount, f.status, f.reason label, f.created_at at from customer_refunds f join orders o on o.id = f.order_id where f.status = 'pending'
        union all
        select 'Retour / litige', r.ref, r.amount, r.status, r.product_title || coalesce(' — ' || r.reason, ''), r.created_at from return_requests r where r.status in ('requested', 'accepted', 'received')) x));
  elsif _kpi in ('tva', 'impot') then
    res := res || jsonb_build_object('provisions', (select coalesce(jsonb_agg(to_jsonb(p) || jsonb_build_object('by', (select full_name from admin_staff where user_id = p.created_by)) order by p.period_start desc), '[]')
        from provisions p where p.kind = case _kpi when 'tva' then 'tva' else 'impot' end),
      'ytd', compta_core((date_trunc('year', now() at time zone 'Africa/Douala')) at time zone 'Africa/Douala', now()),
      'tax', to_jsonb(compta_tax(current_date)));
  elsif _kpi in ('tresorerie', 'cash-flow', 'projection', 'runway') then
    res := res || jsonb_build_object(
      'accounts', (select coalesce(jsonb_agg(to_jsonb(a) order by a.created_at), '[]') from cash_accounts a),
      'movements', (select coalesce(jsonb_agg(to_jsonb(m) || jsonb_build_object('account', a.name, 'order_number', (select order_number from orders where id = m.linked_order_id),
            'by', (select full_name from admin_staff where user_id = m.created_by)) order by m.date desc), '[]')
          from (select * from cash_movements where date >= _from and date < _to order by date desc limit 400) m join cash_accounts a on a.id = m.account_id),
      'by_category', (select coalesce(jsonb_agg(jsonb_build_object('category', category, 'direction', direction, 'v', v)), '[]')
          from (select category, direction, sum(amount) v from cash_movements where cancelled_at is null and date >= _from and date < _to group by 1, 2) x),
      'projection', compta_projection(90),
      'recurring', (select coalesce(jsonb_agg(to_jsonb(e) order by e.amount desc), '[]') from expenses e where e.archived_at is null and e.recurring and (e.end_date is null or e.end_date >= current_date)));
  elsif _kpi in ('depenses', 'charges-fixes') then
    res := res || jsonb_build_object(
      'occurrences', (select coalesce(jsonb_agg(to_jsonb(o) order by o.occ_date desc), '[]') from compta_expense_occ(lf, lt) o),
      'by_category', (select coalesce(jsonb_agg(jsonb_build_object('category', category, 'v', v, 'n', n) order by v desc), '[]') from (select category, sum(amount) v, count(*) n from compta_expense_occ(lf, lt) group by 1) x),
      'expenses', (select coalesce(jsonb_agg(to_jsonb(e) || jsonb_build_object('by', (select full_name from admin_staff where user_id = e.created_by), 'account', (select name from cash_accounts where id = e.account_id)) order by e.date desc), '[]')
          from expenses e where e.archived_at is null and (e.recurring or (e.date >= lf and e.date < lt))),
      'accounts', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'type', type) order by created_at), '[]') from cash_accounts where is_active));
  elsif _kpi = 'rapprochement' then
    res := res || jsonb_build_object(
      'rows', (select coalesce(jsonb_agg(to_jsonb(r) || jsonb_build_object('order_number', o.order_number, 'order_total', o.total_fcfa, 'customer', o.full_name,
            'by', (select full_name from admin_staff where user_id = r.resolved_by)) order by (r.status in ('matched', 'resolved')), coalesce(r.paid_at, r.created_at) desc), '[]')
          from (select * from reconciliation_records order by created_at desc limit 1000) r left join orders o on o.id = r.order_id),
      'cod', (select coalesce(jsonb_agg(to_jsonb(c) order by c.oldest), '[]') from compta_cod() c),
      'accounts', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'type', type) order by created_at), '[]') from cash_accounts where is_active));
  elsif _kpi = 'sante' then
    res := res || jsonb_build_object('rows', (select coalesce(jsonb_agg(to_jsonb(a) order by case a.severity when 'danger' then 0 when 'warning' then 1 else 2 end, a.at desc nulls last), '[]') from compta_anomalies() a));
  elsif _kpi = 'vendeurs-actifs' then
    res := res || jsonb_build_object('rows', (select coalesce(jsonb_agg(x order by x.sales desc), '[]') from (
        select s.name, count(distinct i.order_id) orders, sum(item_net(i.unit_price_fcfa, i.quantity, i.discount_fcfa))::bigint sales,
               sum(item_commission(i.unit_price_fcfa, i.quantity, i.discount_fcfa, i.commission_pct))::bigint commission
        from order_items i join orders o on o.id = i.order_id join sellers s on s.id = i.seller_id
        where o.created_at >= _from and o.created_at < _to and o.status <> 'Annulée' and not coalesce(i.superseded, false) group by s.name) x));
  elsif _kpi = 'clients-recurrents' then
    res := res || jsonb_build_object('rows', (select coalesce(jsonb_agg(x order by x.total_orders desc, x.spent desc), '[]') from (
        select max(o.full_name) name, count(*) filter (where o.created_at >= _from and o.created_at < _to) orders, count(*) total_orders,
               sum(o.total_fcfa) filter (where o.created_at >= _from and o.created_at < _to)::bigint spent, min(o.created_at) first_at
        from orders o where o.status <> 'Annulée' and o.created_at < _to
        group by coalesce(o.user_id::text, right(regexp_replace(coalesce(o.contact_phone, ''), '\D', '', 'g'), 9))
        having count(*) filter (where o.created_at >= _from and o.created_at < _to) > 0 limit 300) x));
  end if;
  return res;
end $$;

-- ───────── Réglages (lecture) ─────────
create or replace function public.admin_compta_settings() returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform admin_guard('admin_compta_settings');
  return jsonb_build_object(
    'tax', to_jsonb(compta_tax(current_date)), 'fees', to_jsonb(compta_fees(current_date)),
    'tax_history', (select coalesce(jsonb_agg(to_jsonb(t) || jsonb_build_object('by', (select full_name from admin_staff where user_id = t.created_by)) order by t.effective_from desc, t.created_at desc), '[]') from tax_config t),
    'fees_history', (select coalesce(jsonb_agg(to_jsonb(f) || jsonb_build_object('by', (select full_name from admin_staff where user_id = f.created_by)) order by f.effective_from desc, f.created_at desc), '[]') from commission_config f),
    'alerts', (select alerts from compta_settings where id = 1),
    'categories', (select coalesce(jsonb_agg(jsonb_build_object('name', name, 'pct', commission_pct) order by sort_order, name), '[]') from categories where parent_id is null),
    'accounts', (select coalesce(jsonb_agg(to_jsonb(a) order by a.created_at), '[]') from cash_accounts a));
end $$;

-- ───────── Saisies ─────────
create or replace function public.admin_compta_save_account(_id uuid, _d jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare rid uuid;
begin
  perform admin_guard('admin_compta_save_account');
  if coalesce(trim(_d ->> 'name'), '') = '' then raise exception 'Donnez un nom au compte.'; end if;
  if _id is null then
    insert into cash_accounts (name, type, opening_balance, opening_date, source, number_hint, note, created_by, updated_by)
    values (trim(_d ->> 'name'), coalesce(_d ->> 'type', 'caisse'), coalesce((_d ->> 'opening_balance')::int, 0), coalesce((_d ->> 'opening_date')::date, current_date),
            coalesce(_d ->> 'source', 'manuel'), nullif(right(regexp_replace(coalesce(_d ->> 'number_hint', ''), '\s', '', 'g'), 4), ''), nullif(_d ->> 'note', ''), auth.uid(), auth.uid())
    returning id into rid;
  else
    update cash_accounts set name = trim(_d ->> 'name'), type = coalesce(_d ->> 'type', type),
      opening_balance = coalesce((_d ->> 'opening_balance')::int, opening_balance), opening_date = coalesce((_d ->> 'opening_date')::date, opening_date),
      number_hint = nullif(right(regexp_replace(coalesce(_d ->> 'number_hint', ''), '\s', '', 'g'), 4), ''), note = nullif(_d ->> 'note', ''),
      is_active = coalesce((_d ->> 'is_active')::boolean, is_active), updated_by = auth.uid(), updated_at = now()
    where id = _id returning id into rid;
    if rid is null then raise exception 'Compte introuvable.'; end if;
  end if;
  perform compta_sync_movements();
  return rid;
end $$;

create or replace function public.admin_compta_save_expense(_id uuid, _d jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare rid uuid; rec boolean := coalesce((_d ->> 'recurring')::boolean, false);
begin
  perform admin_guard('admin_compta_save_expense');
  if coalesce((_d ->> 'amount')::int, 0) <= 0 then raise exception 'Le montant doit être supérieur à 0.'; end if;
  if coalesce(trim(_d ->> 'label'), '') = '' then raise exception 'Indiquez le libellé de la dépense.'; end if;
  if _id is null then
    insert into expenses (date, category, label, amount, vat_amount, recurring, period, end_date, account_id, supplier, attachment_url, note, created_by, updated_by)
    values (coalesce((_d ->> 'date')::date, current_date), _d ->> 'category', trim(_d ->> 'label'), (_d ->> 'amount')::int, coalesce((_d ->> 'vat_amount')::int, 0),
            rec, case when rec then coalesce(nullif(_d ->> 'period', 'ponctuel'), 'mensuel') else 'ponctuel' end, nullif(_d ->> 'end_date', '')::date,
            nullif(_d ->> 'account_id', '')::uuid, nullif(_d ->> 'supplier', ''), nullif(_d ->> 'attachment_url', ''), nullif(_d ->> 'note', ''), auth.uid(), auth.uid())
    returning id into rid;
  else
    update expenses set date = coalesce((_d ->> 'date')::date, date), category = coalesce(_d ->> 'category', category), label = trim(_d ->> 'label'),
      amount = (_d ->> 'amount')::int, vat_amount = coalesce((_d ->> 'vat_amount')::int, 0), recurring = rec,
      period = case when rec then coalesce(nullif(_d ->> 'period', 'ponctuel'), 'mensuel') else 'ponctuel' end, end_date = nullif(_d ->> 'end_date', '')::date,
      account_id = nullif(_d ->> 'account_id', '')::uuid, supplier = nullif(_d ->> 'supplier', ''), attachment_url = coalesce(nullif(_d ->> 'attachment_url', ''), attachment_url),
      note = nullif(_d ->> 'note', ''), updated_by = auth.uid(), updated_at = now()
    where id = _id and archived_at is null returning id into rid;
    if rid is null then raise exception 'Dépense introuvable.'; end if;
  end if;
  perform compta_sync_movements();
  return rid;
end $$;

-- Retirer une dépense : elle est archivée (jamais effacée) et ses sorties de caisse automatiques sont annulées.
create or replace function public.admin_compta_archive_expense(_id uuid, _reason text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform admin_guard('admin_compta_archive_expense');
  if coalesce(trim(_reason), '') = '' then raise exception 'Indiquez la raison.'; end if;
  update expenses set archived_at = now(), archived_by = auth.uid(), note = trim(coalesce(note, '') || ' [Retirée : ' || trim(_reason) || ']') where id = _id and archived_at is null;
  if not found then raise exception 'Dépense introuvable.'; end if;
  update cash_movements m set cancelled_at = now(), cancelled_by = auth.uid(), cancel_reason = 'Dépense retirée : ' || trim(_reason)
    from expenses e where e.id = _id and m.source = 'expense' and m.cancelled_at is null and m.date > now()
      and m.source_id in (select md5(_id::text || g::date::text)::uuid from generate_series(e.date::timestamp, (current_date + 400)::timestamp, interval '1 month') g);
end $$;

create or replace function public.admin_compta_save_movement(_d jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare rid uuid; acc uuid := (_d ->> 'account_id')::uuid; dest uuid := nullif(_d ->> 'to_account', '')::uuid; amt int := (_d ->> 'amount')::int;
  dt timestamptz := coalesce((_d ->> 'date')::timestamptz, now()); oid uuid;
begin
  perform admin_guard('admin_compta_save_movement');
  if coalesce(amt, 0) <= 0 then raise exception 'Le montant doit être supérieur à 0.'; end if;
  if not exists (select 1 from cash_accounts where id = acc and is_active) then raise exception 'Choisissez un compte.'; end if;
  if nullif(trim(_d ->> 'order_number'), '') is not null then
    select id into oid from orders where upper(order_number) = upper(trim(_d ->> 'order_number'));
    if oid is null then raise exception 'Commande % introuvable.', _d ->> 'order_number'; end if;
  end if;
  if dest is not null then
    if dest = acc then raise exception 'Choisissez deux comptes différents.'; end if;
    insert into cash_movements (account_id, date, direction, amount, motif, category, source, created_by)
      values (acc, dt, 'out', amt, coalesce(nullif(trim(_d ->> 'motif'), ''), 'Transfert'), 'transfert', 'manuel', auth.uid()) returning id into rid;
    insert into cash_movements (account_id, date, direction, amount, motif, category, source, created_by)
      values (dest, dt, 'in', amt, coalesce(nullif(trim(_d ->> 'motif'), ''), 'Transfert'), 'transfert', 'manuel', auth.uid());
  else
    insert into cash_movements (account_id, date, direction, amount, motif, category, linked_order_id, source, created_by)
      values (acc, dt, _d ->> 'direction', amt, coalesce(trim(_d ->> 'motif'), ''), coalesce(nullif(_d ->> 'category', ''), 'autre'), oid, 'manuel', auth.uid()) returning id into rid;
  end if;
  perform compta_log('création', 'cash_movements', rid::text, _d);
  return rid;
end $$;

create or replace function public.admin_compta_cancel_movement(_id uuid, _reason text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform admin_guard('admin_compta_cancel_movement');
  if coalesce(trim(_reason), '') = '' then raise exception 'Indiquez la raison de l''annulation.'; end if;
  update cash_movements set cancelled_at = now(), cancelled_by = auth.uid(), cancel_reason = trim(_reason) where id = _id and cancelled_at is null;
  if not found then raise exception 'Mouvement introuvable ou déjà annulé.'; end if;
  perform compta_log('annulation', 'cash_movements', _id::text, jsonb_build_object('raison', _reason));
end $$;

create or replace function public.admin_compta_save_provision(_id uuid, _d jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare rid uuid;
begin
  perform admin_guard('admin_compta_save_provision');
  if _id is null then
    insert into provisions (kind, period_start, period_end, computed_amount, adjusted_amount, note, created_by, updated_by)
    values (_d ->> 'kind', (_d ->> 'period_start')::date, (_d ->> 'period_end')::date, coalesce((_d ->> 'computed_amount')::int, 0),
            nullif(_d ->> 'adjusted_amount', '')::int, nullif(_d ->> 'note', ''), auth.uid(), auth.uid()) returning id into rid;
  else
    update provisions set adjusted_amount = nullif(_d ->> 'adjusted_amount', '')::int, note = nullif(_d ->> 'note', ''), updated_by = auth.uid(), updated_at = now()
      where id = _id returning id into rid;
    if rid is null then raise exception 'Provision introuvable.'; end if;
  end if;
  return rid;
end $$;

create or replace function public.admin_compta_provision_status(_id uuid, _status text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform admin_guard('admin_compta_provision_status');
  if _status not in ('ouverte', 'reversee', 'annulee') then raise exception 'Statut inconnu.'; end if;
  update provisions set status = _status, settled_at = case when _status = 'reversee' then now() end, updated_by = auth.uid(), updated_at = now() where id = _id;
  if not found then raise exception 'Provision introuvable.'; end if;
end $$;

create or replace function public.admin_compta_save_tax(_d jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform admin_guard('admin_compta_save_tax');
  insert into tax_config (effective_from, vat_rate, vat_applies, prices_include_vat, income_tax_rate, min_tax_rate, rounding, vat_due_day, note, created_by)
  values (coalesce((_d ->> 'effective_from')::date, current_date), (_d ->> 'vat_rate')::numeric, coalesce((_d ->> 'vat_applies')::boolean, true),
          coalesce((_d ->> 'prices_include_vat')::boolean, true), (_d ->> 'income_tax_rate')::numeric, (_d ->> 'min_tax_rate')::numeric,
          coalesce(_d ->> 'rounding', 'unite'), coalesce((_d ->> 'vat_due_day')::int, 15), nullif(_d ->> 'note', ''), auth.uid());
end $$;

create or replace function public.admin_compta_save_fees(_d jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform admin_guard('admin_compta_save_fees');
  insert into commission_config (effective_from, service_fee_pct, payment_fee_om_pct, payment_fee_momo_pct, cod_fee_pct, note, created_by)
  values (coalesce((_d ->> 'effective_from')::date, current_date), coalesce((_d ->> 'service_fee_pct')::numeric, 0), coalesce((_d ->> 'payment_fee_om_pct')::numeric, 0),
          coalesce((_d ->> 'payment_fee_momo_pct')::numeric, 0), coalesce((_d ->> 'cod_fee_pct')::numeric, 0), nullif(_d ->> 'note', ''), auth.uid());
end $$;

create or replace function public.admin_compta_save_alerts(_d jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare k text;
begin
  perform admin_guard('admin_compta_save_alerts');
  for k in select jsonb_object_keys(_d) loop
    if k not in ('runway_green', 'runway_orange', 'result_band', 'cash_low', 'cod_orange_days', 'cod_red_days', 'vat_warn_days') or jsonb_typeof(_d -> k) <> 'number' or (_d ->> k)::numeric < 0 then
      raise exception 'Seuil invalide : %', k;
    end if;
  end loop;
  update compta_settings set alerts = alerts || _d, updated_by = auth.uid(), updated_at = now() where id = 1;
end $$;

-- ───────── Rapprochement ─────────
create or replace function public.admin_compta_import_statement(_source text, _account uuid, _rows jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare batch uuid := gen_random_uuid(); r jsonb; n_in int := 0; n_dup int := 0; rid uuid; acc cash_accounts; rr jsonb;
begin
  perform admin_guard('admin_compta_import_statement');
  if _source not in ('orange_money', 'mtn_momo', 'campay', 'banque', 'autre') then raise exception 'Source inconnue.'; end if;
  if jsonb_typeof(_rows) <> 'array' or jsonb_array_length(_rows) = 0 then raise exception 'Le relevé est vide.'; end if;
  if jsonb_array_length(_rows) > 5000 then raise exception 'Relevé trop long : 5 000 lignes au maximum par import.'; end if;
  if _account is not null then select * into acc from cash_accounts where id = _account and is_active; end if;
  for r in select * from jsonb_array_elements(_rows) loop
    if coalesce((r ->> 'amount')::numeric, 0) <= 0 or coalesce(trim(r ->> 'ref'), '') = '' then continue; end if;
    insert into reconciliation_records (source, external_ref, paid_at, amount, payer_phone, label, status, batch_id, account_id, imported_by)
    values (_source, trim(r ->> 'ref'), coalesce((r ->> 'date')::timestamptz, now()), round((r ->> 'amount')::numeric)::int,
            nullif(regexp_replace(coalesce(r ->> 'phone', ''), '[^0-9+]', '', 'g'), ''), nullif(left(r ->> 'label', 300), ''), 'pending', batch, acc.id, auth.uid())
    on conflict do nothing returning id into rid;
    if rid is null then n_dup := n_dup + 1; continue; end if;
    n_in := n_in + 1;
    -- l'encaissement entre dans le compte choisi (s'il est postérieur à son ouverture)
    if acc.id is not null and compta_local(coalesce((r ->> 'date')::timestamptz, now())) >= acc.opening_date then
      insert into cash_movements (account_id, date, direction, amount, motif, category, source, source_id, created_by)
      values (acc.id, coalesce((r ->> 'date')::timestamptz, now()), 'in', round((r ->> 'amount')::numeric)::int, 'Versement ' || trim(r ->> 'ref'), 'commande', 'reconciliation', rid, auth.uid())
      on conflict do nothing;
    end if;
    rid := null;
  end loop;
  rr := compta_reconcile();
  perform compta_log('import relevé', 'reconciliation_records', batch::text, jsonb_build_object('source', _source, 'lignes', n_in, 'doublons', n_dup));
  return jsonb_build_object('imported', n_in, 'duplicates', n_dup) || rr;
end $$;

create or replace function public.admin_compta_run_reconcile() returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform admin_guard('admin_compta_run_reconcile');
  return compta_reconcile();
end $$;

create or replace function public.admin_compta_resolve(_id uuid, _note text, _order_number text default null) returns void
language plpgsql security definer set search_path = public as $$
declare oid uuid;
begin
  perform admin_guard('admin_compta_resolve');
  if coalesce(trim(_note), '') = '' then raise exception 'Expliquez comment l''écart a été réglé.'; end if;
  if nullif(trim(_order_number), '') is not null then
    select id into oid from orders where upper(order_number) = upper(trim(_order_number));
    if oid is null then raise exception 'Commande % introuvable.', _order_number; end if;
  end if;
  update reconciliation_records set status = 'resolved', auto = false, order_id = coalesce(oid, order_id), resolution_note = trim(_note),
    resolved_by = auth.uid(), resolved_at = now(), updated_at = now() where id = _id;
  if not found then raise exception 'Ligne introuvable.'; end if;
  perform compta_log('résolution écart', 'reconciliation_records', _id::text, jsonb_build_object('note', _note, 'commande', _order_number));
end $$;

-- ───────── Journal d'accès ─────────
create or replace function public.admin_compta_log(_action text, _entity text, _details jsonb default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform admin_guard('admin_compta_log');
  if _action not in ('consultation', 'export') then raise exception 'Action inconnue.'; end if;
  perform compta_log(_action, left(_entity, 80), null, _details);
end $$;

create or replace function public.admin_compta_journal(_limit int default 200, _offset int default 0) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform admin_guard('admin_compta_journal');
  return jsonb_build_object('total', (select count(*) from finance_audit_log),
    'rows', (select coalesce(jsonb_agg(to_jsonb(l) order by l.at desc), '[]') from (select * from finance_audit_log order by at desc limit least(_limit, 500) offset greatest(_offset, 0)) l));
end $$;

-- ───────── Export comptable (PDF / Excel) ─────────
create or replace function public.admin_compta_export(_from timestamptz, _to timestamptz) returns jsonb
language plpgsql security definer set search_path = public as $$
declare lf date := compta_local(_from); lt date := compta_local(_to);
begin
  perform admin_guard('admin_compta_export');
  perform compta_sync_movements();
  perform compta_log('export', 'comptabilite', null, jsonb_build_object('du', lf, 'au', lt - 1));
  return jsonb_build_object('from', lf, 'to', lt - 1, 'core', compta_core(_from, _to), 'stock', compta_stock(), 'tax', to_jsonb(compta_tax(lt - 1)),
    'vat_months', compta_series(_from, _to, 'month'),
    'expenses', (select coalesce(jsonb_agg(to_jsonb(o) || jsonb_build_object('supplier', e.supplier, 'attachment', e.attachment_url is not null, 'account', (select name from cash_accounts where id = e.account_id)) order by o.occ_date), '[]')
        from compta_expense_occ(lf, lt) o join expenses e on e.id = o.expense_id),
    'payouts', (select coalesce(jsonb_agg(jsonb_build_object('date', coalesce(w.processed_at, w.created_at), 'seller', s.name, 'amount', w.amount, 'method', w.method ->> 'kind') order by w.processed_at), '[]')
        from seller_withdrawals w join sellers s on s.id = w.seller_id where w.status = 'paid' and coalesce(w.processed_at, w.created_at) >= _from and coalesce(w.processed_at, w.created_at) < _to),
    'sellers_due', (select coalesce(jsonb_agg(jsonb_build_object('seller', s.name, 'due', seller_available_balance(s.id))), '[]') from sellers s where seller_available_balance(s.id) <> 0),
    'movements', (select coalesce(jsonb_agg(jsonb_build_object('date', m.date, 'account', a.name, 'account_type', a.type, 'direction', m.direction, 'amount', m.amount, 'motif', m.motif, 'category', m.category, 'cancelled', m.cancelled_at is not null) order by m.date), '[]')
        from cash_movements m join cash_accounts a on a.id = m.account_id where m.date >= _from and m.date < _to),
    'provisions', (select coalesce(jsonb_agg(to_jsonb(p) order by p.period_start), '[]') from provisions p where p.period_end >= lf and p.period_start < lt),
    'recon', (select jsonb_build_object('total', count(*), 'ok', count(*) filter (where status in ('matched', 'resolved')), 'open', count(*) filter (where status not in ('matched', 'resolved'))) from reconciliation_records where coalesce(paid_at, created_at) >= _from and coalesce(paid_at, created_at) < _to));
end $$;

-- ───────── Droits : section « comptabilite » ─────────
insert into public.admin_fn_sections (fn, sections) values
  ('admin_compta_dashboard', '{comptabilite}'), ('admin_compta_detail', '{comptabilite}'), ('admin_compta_settings', '{comptabilite}'),
  ('admin_compta_save_account', '{comptabilite}'), ('admin_compta_save_expense', '{comptabilite}'), ('admin_compta_archive_expense', '{comptabilite}'),
  ('admin_compta_save_movement', '{comptabilite}'), ('admin_compta_cancel_movement', '{comptabilite}'), ('admin_compta_save_provision', '{comptabilite}'),
  ('admin_compta_provision_status', '{comptabilite}'), ('admin_compta_save_tax', '{comptabilite}'), ('admin_compta_save_fees', '{comptabilite}'),
  ('admin_compta_save_alerts', '{comptabilite}'), ('admin_compta_import_statement', '{comptabilite}'), ('admin_compta_run_reconcile', '{comptabilite}'),
  ('admin_compta_resolve', '{comptabilite}'), ('admin_compta_log', '{comptabilite}'), ('admin_compta_journal', '{comptabilite}'), ('admin_compta_export', '{comptabilite}')
on conflict (fn) do update set sections = excluded.sections;

do $$
declare f text;
begin
  for f in select p.oid::regprocedure::text from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname like 'admin\_compta\_%' loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;

-- ───────── Justificatifs (stockage privé) ─────────
insert into storage.buckets (id, name, public) values ('compta-justificatifs', 'compta-justificatifs', false) on conflict (id) do nothing;
do $$
begin
  if not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname = 'compta-justificatifs: lecture') then
    create policy "compta-justificatifs: lecture" on storage.objects for select to authenticated using (bucket_id = 'compta-justificatifs' and public.compta_can_read());
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname = 'compta-justificatifs: envoi') then
    create policy "compta-justificatifs: envoi" on storage.objects for insert to authenticated with check (bucket_id = 'compta-justificatifs' and public.compta_can_read());
  end if;
end $$;

-- ───────── Temps réel ─────────
do $$
declare t text;
begin
  foreach t in array array['expenses', 'cash_movements', 'reconciliation_records', 'cash_accounts', 'provisions'] loop
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
      execute format('alter publication supabase_realtime add table public.%I', t);
    end if;
  end loop;
end $$;
