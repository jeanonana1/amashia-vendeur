-- ════════════════════════════════════════════════════════════════════
-- Comptabilité v2 — fonctions admin : immobilisations, emprunts, capitaux,
-- nouvelles pages détail, outils de l'assistant (lecture seule) et journal du chat.
-- ════════════════════════════════════════════════════════════════════

-- ───────── Saisies ─────────
create or replace function public.admin_compta_save_asset(_id uuid, _d jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare rid uuid;
begin
  perform admin_guard('admin_compta_save_asset');
  if coalesce(trim(_d ->> 'label'), '') = '' then raise exception 'Indiquez le nom de l''immobilisation.'; end if;
  if coalesce((_d ->> 'amount')::int, 0) <= 0 then raise exception 'Indiquez le prix d''achat.'; end if;
  if coalesce((_d ->> 'useful_life_months')::int, 0) <= 0 then raise exception 'Indiquez la durée d''utilisation (en mois).'; end if;
  if _id is null then
    insert into assets (label, category, purchase_date, amount, useful_life_months, account_id, supplier, attachment_url, note, created_by, updated_by)
    values (trim(_d ->> 'label'), coalesce(_d ->> 'category', 'materiel'), coalesce((_d ->> 'purchase_date')::date, current_date), (_d ->> 'amount')::int,
            (_d ->> 'useful_life_months')::int, nullif(_d ->> 'account_id', '')::uuid, nullif(_d ->> 'supplier', ''), nullif(_d ->> 'attachment_url', ''), nullif(_d ->> 'note', ''), auth.uid(), auth.uid())
    returning id into rid;
  else
    update assets set label = trim(_d ->> 'label'), category = coalesce(_d ->> 'category', category), purchase_date = coalesce((_d ->> 'purchase_date')::date, purchase_date),
      amount = (_d ->> 'amount')::int, useful_life_months = (_d ->> 'useful_life_months')::int, account_id = nullif(_d ->> 'account_id', '')::uuid,
      supplier = nullif(_d ->> 'supplier', ''), attachment_url = coalesce(nullif(_d ->> 'attachment_url', ''), attachment_url), note = nullif(_d ->> 'note', ''),
      updated_by = auth.uid(), updated_at = now()
    where id = _id and archived_at is null returning id into rid;
    if rid is null then raise exception 'Immobilisation introuvable.'; end if;
  end if;
  perform compta_sync_movements();
  return rid;
end $$;

create or replace function public.admin_compta_save_loan(_id uuid, _d jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare rid uuid;
begin
  perform admin_guard('admin_compta_save_loan');
  if coalesce(trim(_d ->> 'label'), '') = '' then raise exception 'Donnez un nom à l''emprunt.'; end if;
  if coalesce((_d ->> 'principal')::int, 0) <= 0 then raise exception 'Indiquez le montant emprunté.'; end if;
  if coalesce((_d ->> 'duration_months')::int, 0) <= 0 then raise exception 'Indiquez la durée (en mois).'; end if;
  if _id is null then
    insert into loans (label, lender, principal, interest_rate, start_date, duration_months, deferral_months, monthly_payment, account_id, note, created_by, updated_by)
    values (trim(_d ->> 'label'), nullif(_d ->> 'lender', ''), (_d ->> 'principal')::int, coalesce((_d ->> 'interest_rate')::numeric, 0), coalesce((_d ->> 'start_date')::date, current_date),
            (_d ->> 'duration_months')::int, coalesce((_d ->> 'deferral_months')::int, 0), nullif(_d ->> 'monthly_payment', '')::int, nullif(_d ->> 'account_id', '')::uuid, nullif(_d ->> 'note', ''), auth.uid(), auth.uid())
    returning id into rid;
  else
    update loans set label = trim(_d ->> 'label'), lender = nullif(_d ->> 'lender', ''), principal = (_d ->> 'principal')::int, interest_rate = coalesce((_d ->> 'interest_rate')::numeric, 0),
      start_date = coalesce((_d ->> 'start_date')::date, start_date), duration_months = (_d ->> 'duration_months')::int, deferral_months = coalesce((_d ->> 'deferral_months')::int, 0),
      monthly_payment = nullif(_d ->> 'monthly_payment', '')::int, account_id = nullif(_d ->> 'account_id', '')::uuid, note = nullif(_d ->> 'note', ''), updated_by = auth.uid(), updated_at = now()
    where id = _id and archived_at is null returning id into rid;
    if rid is null then raise exception 'Emprunt introuvable.'; end if;
  end if;
  perform compta_sync_movements();
  return rid;
end $$;

create or replace function public.admin_compta_save_equity(_id uuid, _d jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare rid uuid;
begin
  perform admin_guard('admin_compta_save_equity');
  if coalesce(trim(_d ->> 'contributor'), '') = '' then raise exception 'Indiquez qui a apporté l''argent.'; end if;
  if coalesce((_d ->> 'amount')::int, 0) <= 0 then raise exception 'Indiquez le montant.'; end if;
  if _id is null then
    insert into equity (date, contributor, kind, amount, account_id, note, created_by, updated_by)
    values (coalesce((_d ->> 'date')::date, current_date), trim(_d ->> 'contributor'), coalesce(_d ->> 'kind', 'capital'), (_d ->> 'amount')::int,
            nullif(_d ->> 'account_id', '')::uuid, nullif(_d ->> 'note', ''), auth.uid(), auth.uid())
    returning id into rid;
  else
    update equity set date = coalesce((_d ->> 'date')::date, date), contributor = trim(_d ->> 'contributor'), kind = coalesce(_d ->> 'kind', kind), amount = (_d ->> 'amount')::int,
      account_id = nullif(_d ->> 'account_id', '')::uuid, note = nullif(_d ->> 'note', ''), updated_by = auth.uid(), updated_at = now()
    where id = _id and archived_at is null returning id into rid;
    if rid is null then raise exception 'Apport introuvable.'; end if;
  end if;
  perform compta_sync_movements();
  return rid;
end $$;

-- Dépenses : canal marketing (pour le CAC)
create or replace function public.admin_compta_save_expense(_id uuid, _d jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare rid uuid; rec boolean := coalesce((_d ->> 'recurring')::boolean, false);
begin
  perform admin_guard('admin_compta_save_expense');
  if coalesce((_d ->> 'amount')::int, 0) <= 0 then raise exception 'Le montant doit être supérieur à 0.'; end if;
  if coalesce(trim(_d ->> 'label'), '') = '' then raise exception 'Indiquez le libellé de la dépense.'; end if;
  if _id is null then
    insert into expenses (date, category, label, amount, vat_amount, recurring, period, end_date, account_id, supplier, attachment_url, note, channel, created_by, updated_by)
    values (coalesce((_d ->> 'date')::date, current_date), _d ->> 'category', trim(_d ->> 'label'), (_d ->> 'amount')::int, coalesce((_d ->> 'vat_amount')::int, 0),
            rec, case when rec then coalesce(nullif(_d ->> 'period', 'ponctuel'), 'mensuel') else 'ponctuel' end, nullif(_d ->> 'end_date', '')::date,
            nullif(_d ->> 'account_id', '')::uuid, nullif(_d ->> 'supplier', ''), nullif(_d ->> 'attachment_url', ''), nullif(_d ->> 'note', ''), case when _d ->> 'category' = 'marketing' then nullif(_d ->> 'channel', '') end, auth.uid(), auth.uid())
    returning id into rid;
  else
    update expenses set date = coalesce((_d ->> 'date')::date, date), category = coalesce(_d ->> 'category', category), label = trim(_d ->> 'label'),
      amount = (_d ->> 'amount')::int, vat_amount = coalesce((_d ->> 'vat_amount')::int, 0), recurring = rec,
      period = case when rec then coalesce(nullif(_d ->> 'period', 'ponctuel'), 'mensuel') else 'ponctuel' end, end_date = nullif(_d ->> 'end_date', '')::date,
      account_id = nullif(_d ->> 'account_id', '')::uuid, supplier = nullif(_d ->> 'supplier', ''), attachment_url = coalesce(nullif(_d ->> 'attachment_url', ''), attachment_url),
      note = nullif(_d ->> 'note', ''), channel = case when coalesce(_d ->> 'category', category) = 'marketing' then nullif(_d ->> 'channel', '') end, updated_by = auth.uid(), updated_at = now()
    where id = _id and archived_at is null returning id into rid;
    if rid is null then raise exception 'Dépense introuvable.'; end if;
  end if;
  perform compta_sync_movements();
  return rid;
end $$;


-- Retirer : archivage (jamais d'effacement), raison obligatoire
create or replace function public.admin_compta_archive_item(_kind text, _id uuid, _reason text) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform admin_guard('admin_compta_archive_item');
  if coalesce(trim(_reason), '') = '' then raise exception 'Indiquez la raison.'; end if;
  if _kind = 'asset' then
    update assets set archived_at = now(), archived_by = auth.uid(), note = trim(coalesce(note, '') || ' [Retirée : ' || trim(_reason) || ']') where id = _id and archived_at is null;
  elsif _kind = 'loan' then
    update loans set archived_at = now(), archived_by = auth.uid(), note = trim(coalesce(note, '') || ' [Retiré : ' || trim(_reason) || ']') where id = _id and archived_at is null;
  elsif _kind = 'equity' then
    update equity set archived_at = now(), archived_by = auth.uid(), note = trim(coalesce(note, '') || ' [Retiré : ' || trim(_reason) || ']') where id = _id and archived_at is null;
  else raise exception 'Élément inconnu.'; end if;
  if not found then raise exception 'Élément introuvable.'; end if;
end $$;

-- seuils : ajout de l'endettement
create or replace function public.admin_compta_save_alerts(_d jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare k text;
begin
  perform admin_guard('admin_compta_save_alerts');
  for k in select jsonb_object_keys(_d) loop
    if k not in ('runway_green', 'runway_orange', 'result_band', 'cash_low', 'cod_orange_days', 'cod_red_days', 'vat_warn_days', 'gearing_orange', 'gearing_red')
       or jsonb_typeof(_d -> k) <> 'number' or (_d ->> k)::numeric < 0 then
      raise exception 'Seuil invalide : %', k;
    end if;
  end loop;
  update compta_settings set alerts = alerts || _d, updated_by = auth.uid(), updated_at = now() where id = 1;
end $$;

create or replace function public.compta_depreciation_one(_asset uuid, _from date, _to date) returns bigint
language sql stable security definer set search_path = public as $$
  select coalesce(round(a.amount::numeric
      * greatest(0, least(_to, (a.purchase_date + make_interval(months => a.useful_life_months))::date) - greatest(_from, a.purchase_date))
      / greatest(1, (a.purchase_date + make_interval(months => a.useful_life_months))::date - a.purchase_date)), 0)::bigint
  from assets a where a.id = _asset
$$;

-- ───────── Données des nouvelles pages détail ─────────
create or replace function public.compta_structure(_from timestamptz, _to timestamptz) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'assets', (select coalesce(jsonb_agg(to_jsonb(a) || jsonb_build_object(
        'dep_period', compta_depreciation_one(a.id, compta_local(_from), compta_local(_to)),
        'dep_total', compta_depreciation_one(a.id, date '1900-01-01', current_date + 1),
        'account', (select name from cash_accounts where id = a.account_id),
        'end_date', (a.purchase_date + make_interval(months => a.useful_life_months))::date) order by a.purchase_date desc), '[]')
      from assets a where a.archived_at is null),
    'loans', (select coalesce(jsonb_agg(to_jsonb(l) || jsonb_build_object(
        'payment', (select s.payment from compta_loan_schedule(l.id) s where s.k = l.deferral_months + 1),
        'remaining', coalesce((select s.remaining from compta_loan_schedule(l.id) s where s.due_date <= current_date order by s.k desc limit 1), l.principal),
        'interest_period', (select coalesce(sum(s.interest), 0) from compta_loan_schedule(l.id) s where s.due_date >= compta_local(_from) and s.due_date < compta_local(_to)),
        'next_due', (select jsonb_build_object('date', s.due_date, 'payment', s.payment) from compta_loan_schedule(l.id) s where s.due_date > current_date order by s.k limit 1),
        'schedule', (select jsonb_agg(to_jsonb(s) order by s.k) from compta_loan_schedule(l.id) s),
        'account', (select name from cash_accounts where id = l.account_id)) order by l.start_date desc), '[]')
      from loans l where l.archived_at is null),
    'equity_rows', (select coalesce(jsonb_agg(to_jsonb(e) || jsonb_build_object('account', (select name from cash_accounts where id = e.account_id)) order by e.date desc), '[]')
      from equity e where e.archived_at is null),
    'accounts', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'type', type) order by created_at), '[]') from cash_accounts where is_active))
$$;

-- CAC par canal : dépenses marketing du canal ÷ nouveaux clients venus de ce canal
create or replace function public.compta_cac_channels(_from timestamptz, _to timestamptz) returns jsonb
language sql stable security definer set search_path = public as $$
  with firsts as (
    select distinct on (ck) ck, created_at, coalesce(nullif(traffic_channel, ''), 'direct') ch
    from (select coalesce(user_id::text, right(regexp_replace(coalesce(contact_phone, ''), '\D', '', 'g'), 9)) ck, created_at, traffic_channel
          from orders where status <> 'Annulée') o
    where ck <> '' order by ck, created_at),
  nc as (select ch, count(*) n from firsts where created_at >= _from and created_at < _to group by ch),
  sp as (select coalesce(nullif(e.channel, ''), 'non_precise') ch, sum(x.amount - x.vat_amount) v
         from compta_expense_occ(compta_local(_from), compta_local(_to)) x join expenses e on e.id = x.expense_id
         where x.category = 'marketing' group by 1)
  select coalesce(jsonb_agg(jsonb_build_object('channel', coalesce(nc.ch, sp.ch), 'new_customers', coalesce(nc.n, 0), 'spend', coalesce(sp.v, 0),
      'cac', case when coalesce(nc.n, 0) > 0 and coalesce(sp.v, 0) > 0 then round(sp.v::numeric / nc.n) end) order by coalesce(sp.v, 0) desc, coalesce(nc.n, 0) desc), '[]')
  from nc full join sp on sp.ch = nc.ch
$$;

-- Les nouvelles pages s'appuient sur la fonction existante, enrichie
create or replace function public.admin_compta_detail2(_kpi text, _from timestamptz, _to timestamptz) returns jsonb
language plpgsql security definer set search_path = public as $$
declare res jsonb;
begin
  perform admin_guard('admin_compta_detail');
  if _kpi in ('amortissements', 'ebit', 'resultat-financier', 'endettement', 'fonds-de-roulement', 'bfr', 'caf', 'rentabilite', 'valeur-ajoutee', 'ebitda', 'cac-ltv', 'cascade') then
    perform compta_sync_movements();
    res := jsonb_build_object('kpi', _kpi, 'cur', compta_core(_from, _to), 'prev', compta_core(_from - (_to - _from), _from), 'stock', compta_stock());
    if _kpi not in ('fonds-de-roulement', 'bfr', 'endettement') then res := res || jsonb_build_object('series', compta_series(_from, _to)); end if;
    if _kpi in ('amortissements', 'ebit', 'resultat-financier', 'endettement', 'fonds-de-roulement', 'caf', 'rentabilite', 'bfr') then
      res := res || compta_structure(_from, _to);
    end if;
    if _kpi in ('valeur-ajoutee', 'ebitda', 'cascade') then
      res := res || jsonb_build_object('by_category', (select coalesce(jsonb_agg(jsonb_build_object('category', category, 'v', v) order by v desc), '[]')
        from (select category, sum(amount - vat_amount) v from compta_expense_occ(compta_local(_from), compta_local(_to)) group by 1) x));
    end if;
    if _kpi = 'cac-ltv' then res := res || jsonb_build_object('channels', compta_cac_channels(_from, _to)); end if;
    return res;
  end if;
  return admin_compta_detail(_kpi, _from, _to);
end $$;

-- ───────── Assistant « Parler avec mes chiffres » : outils en LECTURE SEULE ─────────
-- Renvoie uniquement des agrégats (jamais de nom de client, de téléphone ou de numéro de paiement).
create or replace function public.compta_pick(_j jsonb, _keys text[]) returns jsonb
language sql immutable as $$ select coalesce(jsonb_object_agg(k, _j -> k), '{}') from unnest(_keys) k where _j ? k $$;

create or replace function public.admin_compta_ai(_tool text, _args jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  f timestamptz := coalesce((_args ->> 'from')::timestamptz, (date_trunc('month', now() at time zone 'Africa/Douala')) at time zone 'Africa/Douala');
  t timestamptz := coalesce((_args ->> 'to')::timestamptz, now());
  cascade_keys text[] := array['gmv', 'revenue', 'commission_ht', 'service_ht', 'delivery_margin', 'prime_ht', 'penalties', 'direct_costs', 'payment_fees', 'refunds_amachia',
    'cc_cost', 'platform_discounts', 'points', 'gross_margin', 'external_costs', 'value_added', 'personnel', 'taxes_duties', 'ebitda', 'ebitda_margin', 'depreciation',
    'ebit', 'financial_result', 'ebt', 'income_tax', 'net_result', 'net_margin_pct', 'caf'];
  activity_keys text[] := array['orders', 'orders_valid', 'orders_cancelled', 'delivered', 'aov', 'success_rate', 'sellers_active', 'customers', 'new_customers', 'repeat_rate', 'cac', 'ltv', 'breakeven', 'marketing'];
  stock_keys text[] := array['has_accounts', 'cash_total', 'passage', 'net_cash', 'sellers_due', 'withdrawals_pending', 'sellers_negative', 'cod_total', 'cod_oldest', 'cod_couriers',
    'refunds_pending', 'disputes_open', 'vat_due', 'vat_month', 'vat_due_date', 'tax_ytd', 'tax_provisioned', 'burn', 'runway', 'equity', 'loans_remaining', 'assets_net',
    'retained', 'fr', 'bfr', 'fr_minus_bfr', 'gearing', 'roi', 'anomalies', 'recon'];
  c jsonb; c2 jsonb; s jsonb;
begin
  perform admin_guard('admin_compta_ai');
  if t <= f then raise exception 'Période invalide.'; end if;
  if _tool = 'get_pnl_cascade' then
    c := compta_core(f, t);
    return jsonb_build_object('periode', jsonb_build_object('du', compta_local(f), 'au', compta_local(t) - 1), 'cascade', compta_pick(c, cascade_keys),
      'unite', 'FCFA hors TVA', 'note', 'GMV = volume des ventes, ce n''est pas un revenu d''Amachia.');
  elsif _tool = 'get_kpi' then
    c := compta_core(f, t); s := compta_stock();
    return jsonb_build_object('periode', jsonb_build_object('du', compta_local(f), 'au', compta_local(t) - 1),
      'indicateur', _args ->> 'name', 'valeur', coalesce(c -> (_args ->> 'name'), s -> (_args ->> 'name')),
      'disponibles', to_jsonb(cascade_keys || activity_keys || stock_keys || array['cash_in', 'cash_out', 'cash_flow', 'vat_collected', 'vat_deductible', 'vat_net']));
  elsif _tool = 'get_activity' then
    c := compta_core(f, t);
    return jsonb_build_object('periode', jsonb_build_object('du', compta_local(f), 'au', compta_local(t) - 1), 'activite', compta_pick(c, activity_keys));
  elsif _tool = 'get_treasury' then
    s := compta_stock();
    return jsonb_build_object('situation_actuelle', compta_pick(s, stock_keys),
      'comptes', (select coalesce(jsonb_agg(jsonb_build_object('nom', name, 'type', type, 'solde', current_balance)), '[]') from cash_accounts where is_active),
      'projection_90j', (select p - 'points' from compta_projection(90) p));
  elsif _tool = 'get_cashflow' then
    c := compta_core(f, t);
    return jsonb_build_object('periode', jsonb_build_object('du', compta_local(f), 'au', compta_local(t) - 1),
      'entrees', c -> 'cash_in', 'sorties', c -> 'cash_out', 'flux_net', c -> 'cash_flow',
      'par_nature', (select coalesce(jsonb_agg(jsonb_build_object('nature', category, 'sens', direction, 'montant', v)), '[]')
        from (select category, direction, sum(amount) v from cash_movements where cancelled_at is null and date >= f and date < t group by 1, 2) x));
  elsif _tool = 'compare_periods' then
    c := compta_core(f, t);
    c2 := compta_core(coalesce((_args ->> 'from_b')::timestamptz, f - (t - f)), coalesce((_args ->> 'to_b')::timestamptz, f));
    return jsonb_build_object('periode_a', jsonb_build_object('du', compta_local(f), 'au', compta_local(t) - 1), 'a', compta_pick(c, cascade_keys || activity_keys),
      'periode_b', jsonb_build_object('du', compta_local(coalesce((_args ->> 'from_b')::timestamptz, f - (t - f))), 'au', compta_local(coalesce((_args ->> 'to_b')::timestamptz, f)) - 1),
      'b', compta_pick(c2, cascade_keys || activity_keys));
  elsif _tool = 'get_expenses_breakdown' then
    return jsonb_build_object('periode', jsonb_build_object('du', compta_local(f), 'au', compta_local(t) - 1),
      'par_categorie', (select coalesce(jsonb_agg(jsonb_build_object('categorie', category, 'ttc', ttc, 'ht', ht, 'nombre', n) order by ttc desc), '[]')
        from (select category, sum(amount) ttc, sum(amount - vat_amount) ht, count(*) n from compta_expense_occ(compta_local(f), compta_local(t)) group by 1) x),
      'charges_fixes_mensuelles', compta_burn(current_date));
  elsif _tool = 'get_alerts' then
    s := compta_stock();
    return jsonb_build_object('situation', compta_pick(s, stock_keys), 'seuils', s -> 'alerts',
      'anomalies', (select coalesce(jsonb_agg(jsonb_build_object('type', kind, 'gravite', severity, 'nombre', n, 'montant_total', m)), '[]')
        from (select kind, severity, count(*) n, sum(amount) m from compta_anomalies() group by 1, 2) a));
  end if;
  raise exception 'Outil inconnu : %', _tool;
end $$;

-- Journal des échanges du chat
create or replace function public.admin_compta_chat_log(_question text, _answer text, _sources jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform admin_guard('admin_compta_chat_log');
  perform compta_log('assistant', 'assistant', null, jsonb_build_object('question', left(_question, 2000), 'reponse', left(_answer, 6000), 'sources', _sources));
end $$;

-- ───────── Export : immobilisations, emprunts, capitaux ─────────
create or replace function public.admin_compta_export2(_from timestamptz, _to timestamptz) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform admin_guard('admin_compta_export');
  return admin_compta_export(_from, _to) || compta_structure(_from, _to);
end $$;

revoke all on function public.compta_structure(timestamptz, timestamptz), public.compta_depreciation_one(uuid, date, date),
  public.compta_cac_channels(timestamptz, timestamptz) from public, anon, authenticated;

insert into public.admin_fn_sections (fn, sections) values
  ('admin_compta_save_asset', '{comptabilite}'), ('admin_compta_save_loan', '{comptabilite}'), ('admin_compta_save_equity', '{comptabilite}'),
  ('admin_compta_archive_item', '{comptabilite}'), ('admin_compta_ai', '{comptabilite}'), ('admin_compta_chat_log', '{comptabilite}')
on conflict (fn) do update set sections = excluded.sections;

do $$
declare f text;
begin
  for f in select p.oid::regprocedure::text from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname like 'admin\_compta\_%' loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;
