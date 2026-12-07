-- ════════════════════════════════════════════════════════════════════════════
-- Calling Center v2 : confirmation téléphonique obligatoire avant l'envoi aux livreurs,
-- bonus de confirmation, relance des paniers abandonnés, vue superviseur, performance.
-- Additif : les commandes déjà passées ne sont pas concernées (cc_needs_confirm = false).
-- ════════════════════════════════════════════════════════════════════════════

alter table public.callcenter_settings add column if not exists confirm_required boolean not null default true;
alter table public.callcenter_settings add column if not exists confirm_bonus_kind text not null default 'percent';
alter table public.callcenter_settings add column if not exists confirm_bonus_value numeric not null default 1;
alter table public.callcenter_settings add column if not exists cart_min_hours int not null default 1;

alter table public.orders add column if not exists cc_needs_confirm boolean not null default false;
alter table public.orders add column if not exists cc_confirmed_at timestamptz;
alter table public.orders add column if not exists cc_confirmed_agent uuid references public.callcenter_agents(id) on delete set null;
alter table public.orders add column if not exists cc_confirmed_user uuid;
alter table public.orders add column if not exists cc_confirm_kind text;
alter table public.orders add column if not exists cc_confirm_value numeric;
alter table public.orders add column if not exists cc_attempts int not null default 0;
alter table public.orders add column if not exists cc_last_attempt_at timestamptz;
alter table public.orders add column if not exists cc_last_note text;
alter table public.orders add column if not exists cc_claimed_agent uuid;
alter table public.orders add column if not exists cc_claimed_user uuid;
alter table public.orders add column if not exists cc_claimed_at timestamptz;
create index if not exists orders_cc_pending_idx on public.orders (created_at) where cc_needs_confirm and cc_confirmed_at is null;
create index if not exists orders_cc_confirmed_idx on public.orders (cc_confirmed_agent) where cc_confirmed_agent is not null;

-- appels : qui les a notés (un superviseur peut aussi noter un appel)
alter table public.callcenter_calls alter column agent_id drop not null;
alter table public.callcenter_calls add column if not exists user_id uuid;
alter table public.callcenter_calls drop constraint if exists callcenter_calls_outcome_check;
alter table public.callcenter_calls add constraint callcenter_calls_outcome_check
  check (outcome in ('commande', 'renseignement', 'rappel', 'reclamation', 'sans_suite', 'confirmation', 'injoignable', 'annulation'));

-- relances des paniers abandonnés
create table if not exists public.callcenter_cart_calls (
  id uuid primary key default gen_random_uuid(),
  agent_id uuid references public.callcenter_agents(id) on delete set null,
  user_id uuid,                      -- membre de l'équipe qui a appelé
  customer_id uuid not null,         -- client propriétaire du panier
  outcome text not null check (outcome in ('injoignable', 'rappel', 'pas_interesse', 'recupere')),
  note text,
  callback_at timestamptz,
  order_id uuid references public.orders(id) on delete set null,
  created_at timestamptz not null default now()
);
create index if not exists callcenter_cart_calls_cust_idx on public.callcenter_cart_calls (customer_id, created_at desc);
alter table public.callcenter_cart_calls enable row level security;

-- toute nouvelle commande attend la confirmation du Calling Center (si le réglage est actif)
create or replace function public.trg_cc_needs_confirm() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.cc_needs_confirm := coalesce((select confirm_required from callcenter_settings where id = 1), false);
  return new;
end $$;
drop trigger if exists orders_cc_needs_confirm on public.orders;
create trigger orders_cc_needs_confirm before insert on public.orders for each row execute function public.trg_cc_needs_confirm();

-- envoi aux livreurs : seulement une fois la commande confirmée
create or replace function public.orders_courier_feed() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' and coalesce(new.total_fcfa, 0) > 0 and new.status not in ('Annulée', 'Livrée')
     and (not new.cc_needs_confirm or new.cc_confirmed_at is not null)
     and (coalesce(old.total_fcfa, 0) = 0 or (old.cc_confirmed_at is null and new.cc_confirmed_at is not null))
     and not exists (select 1 from courier_feed f where f.order_id = new.id and f.kind = 'new_order') then
    insert into courier_feed (kind, order_id, city) values ('new_order', new.id, order_courier_city(new));
  elsif tg_op = 'UPDATE' and new.status = 'Annulée' and old.status is distinct from 'Annulée' then
    insert into courier_feed (kind, order_id, city, courier_id) values ('cancelled', new.id, order_courier_city(new), (select d.courier_id from deliveries d where d.order_id = new.id));
  end if;
  return new;
exception when others then return new;
end $$;

drop trigger if exists orders_courier_feed on public.orders;
create trigger orders_courier_feed after update of status, total_fcfa, cc_confirmed_at on public.orders for each row execute function public.orders_courier_feed();

do $$
declare d text;
begin
  d := pg_get_functiondef('public.dispatch_eligible(public.orders,public.couriers)'::regprocedure);
  if position('cc_needs_confirm' in d) = 0 then
    d := replace(d, E'begin\n  if c.id is null or c.status', E'begin\n  -- commande pas encore confirmée par le Calling Center : invisible pour les livreurs\n  if o.cc_needs_confirm and o.cc_confirmed_at is null then return null; end if;\n  if c.id is null or c.status');
    if position('cc_needs_confirm' in d) = 0 then raise exception 'dispatch_eligible : modification impossible'; end if;
    execute d;
  end if;
end $$;

-- Bonus de confirmation (versé quand la commande confirmée est livrée)
create or replace function public.callcenter_confirm_bonus(o public.orders) returns int
language sql stable set search_path = public as $$
  select case when o.cc_confirmed_agent is null or o.cc_confirm_kind is null then 0
    when o.cc_confirm_kind = 'fixed' then round(coalesce(o.cc_confirm_value, 0))::int
    else round(greatest(0, coalesce(o.subtotal_fcfa, 0) - coalesce(o.discount_fcfa, 0)) * coalesce(o.cc_confirm_value, 0) / 100.0)::int end
$$;

-- Contexte : agent connecté, ou superviseur (super administrateur / accès « pilotage »)
create or replace function public.cc_ctx(_fn text, _view uuid default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.callcenter_agents; em text; s public.admin_staff; sup boolean;
begin
  perform public.admin_guard(_fn);
  select * into s from admin_staff where user_id = auth.uid();
  sup := coalesce(s.is_super, false) or 'callcenter_admin' = any(coalesce(s.permissions, '{}'));
  select * into a from callcenter_agents where user_id = auth.uid();
  if a.id is null then
    select email into em from auth.users where id = auth.uid();
    update callcenter_agents set user_id = auth.uid() where user_id is null and lower(email) = lower(em) returning * into a;
  end if;
  if not sup then
    if a.id is null then raise exception 'Votre compte n''est pas enregistré comme agent du Calling Center.' using errcode = '42501'; end if;
    if a.status <> 'active' then raise exception 'Votre accès agent Calling Center est suspendu.' using errcode = '42501'; end if;
  end if;
  return jsonb_build_object('supervisor', sup,
    'own', case when a.id is not null and a.status = 'active' then a.id end,
    'view', case when sup then _view else a.id end);
end $$;

create or replace function public.cc_pending_json(o public.orders) returns jsonb
language sql stable security definer set search_path = public as $$
  select public.cc_order_json(o) || jsonb_build_object('email', o.contact_email, 'address', o.address_details, 'payment', o.payment_method,
    'shipping_mode', o.shipping_mode, 'agency', o.shipping_agency_name, 'attempts', o.cc_attempts, 'last_attempt_at', o.cc_last_attempt_at, 'last_note', o.cc_last_note,
    'claimed_by', case when o.cc_claimed_at > now() - interval '10 minutes' then coalesce((select full_name from callcenter_agents where id = o.cc_claimed_agent), (select full_name from admin_staff where user_id = o.cc_claimed_user)) end,
    'claimed_mine', o.cc_claimed_at > now() - interval '10 minutes' and o.cc_claimed_user = auth.uid(),
    'via_callcenter', o.callcenter_agent_id is not null)
$$;

-- ── Espace Calling Center (agent ou superviseur) ──
drop function if exists public.cc_me();
create or replace function public.cc_me(_agent uuid default null) returns jsonb
language plpgsql security definer set search_path = public as $$
declare x jsonb := public.cc_ctx('cc_me', _agent); v uuid := nullif(x->>'view', '')::uuid; sup boolean := (x->>'supervisor')::boolean;
  a public.callcenter_agents; st public.callcenter_settings; earned int; paid int; dayf timestamptz := date_trunc('day', now() at time zone 'Africa/Douala') at time zone 'Africa/Douala';
  monthf timestamptz := date_trunc('month', now() at time zone 'Africa/Douala') at time zone 'Africa/Douala'; glob boolean;
begin
  select * into st from callcenter_settings where id = 1;
  glob := v is null;   -- superviseur sans agent choisi : vue globale
  if not glob then select * into a from callcenter_agents where id = v; end if;
  select coalesce(sum(public.callcenter_commission(o)) filter (where o.status = 'Livrée' and (glob or o.callcenter_agent_id = v)), 0)
       + coalesce(sum(public.callcenter_confirm_bonus(o)) filter (where o.status = 'Livrée' and (glob or o.cc_confirmed_agent = v)), 0)
    into earned from orders o where o.callcenter_agent_id is not null or o.cc_confirmed_agent is not null;
  select coalesce(sum(amount_fcfa), 0) into paid from callcenter_payouts where glob or agent_id = v;
  return jsonb_build_object(
    'supervisor', sup, 'own', x->'own', 'global', glob,
    'agent', case when glob then null else jsonb_build_object('id', a.id, 'code', a.agent_code, 'full_name', a.full_name, 'email', a.email, 'phone', a.phone, 'line_phone', a.line_phone, 'city', a.city, 'since', a.created_at) end,
    'agents', case when sup then (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'code', agent_code, 'full_name', full_name, 'status', status) order by full_name), '[]') from callcenter_agents) end,
    'rule', case when glob then (select jsonb_build_object('kind', commission_kind, 'value', commission_value, 'custom', false) from callcenter_settings where id = 1) else public.cc_rule(a) end,
    'confirm_rule', jsonb_build_object('kind', st.confirm_bonus_kind, 'value', st.confirm_bonus_value, 'required', st.confirm_required),
    'stats', (select jsonb_build_object(
        'orders', count(*) filter (where o.callcenter_agent_id is not null and (glob or o.callcenter_agent_id = v)),
        'today', count(*) filter (where o.callcenter_agent_id is not null and (glob or o.callcenter_agent_id = v) and o.created_at >= dayf),
        'month', count(*) filter (where o.callcenter_agent_id is not null and (glob or o.callcenter_agent_id = v) and o.created_at >= monthf),
        'delivered', count(*) filter (where o.callcenter_agent_id is not null and (glob or o.callcenter_agent_id = v) and o.status = 'Livrée'),
        'confirmed', count(*) filter (where o.cc_confirmed_agent is not null and o.callcenter_agent_id is null and (glob or o.cc_confirmed_agent = v)),
        'confirmed_today', count(*) filter (where o.cc_confirmed_agent is not null and o.callcenter_agent_id is null and (glob or o.cc_confirmed_agent = v) and o.cc_confirmed_at >= dayf),
        'confirmed_delivered', count(*) filter (where o.cc_confirmed_agent is not null and o.callcenter_agent_id is null and (glob or o.cc_confirmed_agent = v) and o.status = 'Livrée'),
        'pending_bonus', coalesce(sum(public.callcenter_commission(o)) filter (where o.status not in ('Livrée', 'Annulée') and (glob or o.callcenter_agent_id = v)), 0)
                       + coalesce(sum(public.callcenter_confirm_bonus(o)) filter (where o.status not in ('Livrée', 'Annulée') and (glob or o.cc_confirmed_agent = v)), 0),
        'earned', earned, 'paid', paid, 'balance', earned - paid,
        'to_confirm', (select count(*) from orders p where p.cc_needs_confirm and p.cc_confirmed_at is null and p.status not in ('Annulée', 'Livrée') and coalesce(p.total_fcfa, 0) > 0),
        'calls_today', (select count(*) from callcenter_calls c where (glob or c.agent_id = v) and c.created_at >= dayf))
      from orders o where o.callcenter_agent_id is not null or o.cc_confirmed_agent is not null),
    -- file commune : nouvelles commandes du site à confirmer par téléphone
    'to_confirm', (select coalesce(jsonb_agg(public.cc_pending_json(o) order by o.created_at), '[]') from (
        select * from orders where cc_needs_confirm and cc_confirmed_at is null and status not in ('Annulée', 'Livrée') and coalesce(total_fcfa, 0) > 0 order by created_at limit 100) o),
    'confirmed', (select coalesce(jsonb_agg(public.cc_order_json(o) || jsonb_build_object('bonus', public.callcenter_confirm_bonus(o), 'confirmed_at', o.cc_confirmed_at,
         'by', (select full_name from callcenter_agents where id = o.cc_confirmed_agent)) order by o.cc_confirmed_at desc), '[]') from (
        select * from orders where cc_confirmed_at is not null and callcenter_agent_id is null and cc_needs_confirm and (glob or cc_confirmed_agent = v) order by cc_confirmed_at desc limit 60) o),
    'orders', (select coalesce(jsonb_agg(public.cc_order_json(o) || jsonb_build_object('agent', (select full_name from callcenter_agents where id = o.callcenter_agent_id)) order by o.created_at desc), '[]') from (
        select * from orders where callcenter_agent_id is not null and (glob or callcenter_agent_id = v) order by created_at desc limit 60) o),
    'calls', (select coalesce(jsonb_agg(to_jsonb(c) - 'agent_id' order by c.created_at desc), '[]') from (
        select c.*, o.order_number, ag.full_name as agent from callcenter_calls c left join orders o on o.id = c.order_id left join callcenter_agents ag on ag.id = c.agent_id
        where glob or c.agent_id = v order by c.created_at desc limit 80) c),
    'callbacks', (select coalesce(jsonb_agg(to_jsonb(c) - 'agent_id' order by c.callback_at), '[]') from callcenter_calls c where (glob or c.agent_id = v) and c.outcome = 'rappel' and not c.callback_done),
    'payouts', (select coalesce(jsonb_agg(to_jsonb(p) - 'created_by' order by p.paid_at desc), '[]') from callcenter_payouts p where glob or p.agent_id = v),
    -- paniers abandonnés à relancer (clients connectés avec articles au panier, sans commande depuis)
    'carts', (with c as (
        select ci.user_id, max(ci.updated_at) last_at, sum(ci.quantity) qty, sum(ci.quantity * p.price_fcfa) value,
          jsonb_agg(jsonb_build_object('productId', p.id, 'title', p.title, 'image', p.images->>0, 'price', p.price_fcfa, 'stock', p.stock, 'quantity', ci.quantity,
            'color', ci.color, 'size', ci.size, 'colors', p.colors, 'sizes', p.sizes, 'ref_no', p.ref_no) order by ci.updated_at desc) items
        from cart_items ci join products p on p.id = ci.product_id and p.is_published and p.stock > 0
        group by ci.user_id)
      select coalesce(jsonb_agg(jsonb_build_object('user_id', c.user_id, 'name', coalesce(nullif(pr.full_name, ''), split_part(pr.email, '@', 1)), 'email', pr.email, 'phone', pr.phone,
          'value', c.value, 'qty', c.qty, 'items', c.items, 'last_at', c.last_at,
          'last_call', (select jsonb_build_object('outcome', k.outcome, 'note', k.note, 'at', k.created_at, 'callback_at', k.callback_at, 'by', coalesce(ag.full_name, s.full_name))
                        from callcenter_cart_calls k left join callcenter_agents ag on ag.id = k.agent_id left join admin_staff s on s.user_id = k.user_id
                        where k.customer_id = c.user_id and k.created_at > c.last_at order by k.created_at desc limit 1),
          'addr', (select jsonb_build_object('city', ad.city, 'district', ad.district, 'details', ad.details) from addresses ad where ad.user_id = c.user_id order by ad.is_default desc nulls last, ad.created_at desc limit 1)
        ) order by c.last_at desc), '[]')
      from c join profiles pr on pr.id = c.user_id
      where c.last_at < now() - make_interval(hours => st.cart_min_hours) and c.last_at > now() - interval '14 days'
        and not exists (select 1 from orders o where o.user_id = c.user_id and o.created_at > c.last_at)
        and not exists (select 1 from callcenter_cart_calls k where k.customer_id = c.user_id and k.created_at > c.last_at and k.outcome in ('recupere', 'pas_interesse')))
  );
end $$;

-- Prendre une commande à confirmer (évite que deux agents appellent le même client) : 10 minutes
create or replace function public.cc_claim(_order uuid) returns void
language plpgsql security definer set search_path = public as $$
declare x jsonb := public.cc_ctx('cc_claim'); o public.orders;
begin
  select * into o from orders where id = _order for update;
  if o.id is null or not o.cc_needs_confirm or o.cc_confirmed_at is not null then raise exception 'Cette commande n''est plus à confirmer.'; end if;
  if o.cc_claimed_at > now() - interval '10 minutes' and o.cc_claimed_user is distinct from auth.uid() then raise exception 'Un autre agent appelle déjà ce client.'; end if;
  update orders set cc_claimed_user = auth.uid(), cc_claimed_agent = nullif(x->>'own', '')::uuid, cc_claimed_at = now() where id = _order;
end $$;

-- Confirmation après l'appel : la commande part chez les livreurs
create or replace function public.cc_confirm(_order uuid, _note text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare x jsonb := public.cc_ctx('cc_confirm'); ag uuid := nullif(x->>'own', '')::uuid; o public.orders; st public.callcenter_settings;
begin
  select * into st from callcenter_settings where id = 1;
  select * into o from orders where id = _order for update;
  if o.id is null or o.status in ('Annulée', 'Livrée') then raise exception 'Cette commande n''est plus à confirmer.'; end if;
  if o.cc_confirmed_at is not null then raise exception 'Cette commande a déjà été confirmée.'; end if;
  if o.cc_claimed_at > now() - interval '10 minutes' and o.cc_claimed_user is distinct from auth.uid() then raise exception 'Un autre agent appelle déjà ce client.'; end if;
  update orders set cc_confirmed_at = now(), cc_confirmed_agent = ag, cc_confirmed_user = auth.uid(),
    cc_confirm_kind = case when ag is not null then st.confirm_bonus_kind end, cc_confirm_value = case when ag is not null then st.confirm_bonus_value end,
    cc_last_note = coalesce(nullif(btrim(_note), ''), cc_last_note), cc_claimed_at = null
  where id = _order returning * into o;
  insert into callcenter_calls (agent_id, user_id, caller_phone, caller_name, outcome, notes, order_id)
  values (ag, auth.uid(), o.contact_phone, o.full_name, 'confirmation', nullif(btrim(_note), ''), o.id);
  return jsonb_build_object('order_number', o.order_number, 'bonus', public.callcenter_confirm_bonus(o));
end $$;

-- Client injoignable : tentative notée, la commande reste dans la file
create or replace function public.cc_unreachable(_order uuid, _note text) returns void
language plpgsql security definer set search_path = public as $$
declare x jsonb := public.cc_ctx('cc_unreachable'); o public.orders;
begin
  update orders set cc_attempts = cc_attempts + 1, cc_last_attempt_at = now(), cc_last_note = coalesce(nullif(btrim(_note), ''), 'Client injoignable'), cc_claimed_at = null
  where id = _order and cc_confirmed_at is null returning * into o;
  if o.id is null then raise exception 'Cette commande n''est plus à confirmer.'; end if;
  insert into callcenter_calls (agent_id, user_id, caller_phone, caller_name, outcome, notes, order_id)
  values (nullif(x->>'own', '')::uuid, auth.uid(), o.contact_phone, o.full_name, 'injoignable', nullif(btrim(_note), ''), o.id);
end $$;

-- Le client renonce : commande annulée (mêmes effets qu'une annulation depuis l'admin)
create or replace function public.cc_cancel(_order uuid, _reason text) returns void
language plpgsql security definer set search_path = public as $$
declare x jsonb := public.cc_ctx('cc_cancel'); o public.orders;
begin
  if coalesce(btrim(_reason), '') = '' then raise exception 'Indiquez la raison de l''annulation.'; end if;
  select * into o from orders where id = _order for update;
  if o.id is null or o.status in ('Annulée', 'Livrée', 'Expédiée') then raise exception 'Cette commande ne peut plus être annulée ici.'; end if;
  if o.cc_confirmed_at is not null then raise exception 'Commande déjà confirmée : demandez à un administrateur.'; end if;
  update orders set status = 'Annulée', updated_at = now(), cc_last_note = btrim(_reason), cc_claimed_at = null, admin_status = 'cancelled', admin_status_at = now() where id = _order;
  update order_items set seller_status = 'cancelled' where order_id = _order and seller_status <> 'cancelled';
  perform add_order_event(_order, 'cancelled', 'Annulée');
  insert into reward_transactions (user_id, points, type, description, order_id)
  select o.user_id, o.points_used, 'cancellation', 'Points rendus (commande annulée)', o.id
  where o.points_used > 0 and not exists (select 1 from reward_transactions r where r.order_id = o.id and r.type = 'cancellation');
  insert into callcenter_calls (agent_id, user_id, caller_phone, caller_name, outcome, notes, order_id)
  values (nullif(x->>'own', '')::uuid, auth.uid(), o.contact_phone, o.full_name, 'annulation', btrim(_reason), o.id);
end $$;

-- Relance d'un panier abandonné
create or replace function public.cc_cart_log(_customer uuid, _outcome text, _note text, _callback timestamptz) returns void
language plpgsql security definer set search_path = public as $$
declare x jsonb := public.cc_ctx('cc_cart_log');
begin
  if _outcome not in ('injoignable', 'rappel', 'pas_interesse') then raise exception 'Résultat invalide.'; end if;
  if _outcome = 'rappel' and _callback is null then raise exception 'Indiquez quand rappeler le client.'; end if;
  insert into callcenter_cart_calls (agent_id, user_id, customer_id, outcome, note, callback_at)
  values (nullif(x->>'own', '')::uuid, auth.uid(), _customer, _outcome, nullif(btrim(_note), ''), _callback);
end $$;

-- Les autres fonctions de l'espace passent au nouveau contexte (agent ou superviseur)
create or replace function public.cc_products(_q text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare x jsonb := public.cc_ctx('cc_products'); q text := btrim(coalesce(_q, ''));
begin
  return (select coalesce(jsonb_agg(r), '[]') from (
    select p.id, p.title, p.price_fcfa as price, p.stock, p.ref_no, p.sku, p.colors, p.sizes, p.images->>0 as image, s.name as seller
    from products p left join sellers s on s.id = p.seller_id
    where p.is_published and p.stock > 0 and (q = '' or p.title ilike '%' || q || '%' or p.sku ilike q || '%' or p.ref_no::text = q)
    order by (q <> '' and p.title ilike q || '%') desc, p.updated_at desc nulls last limit 24) r);
end $$;

create or replace function public.cc_districts(_city text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare x jsonb := public.cc_ctx('cc_districts');
begin
  return jsonb_build_object('local', public.is_local_city(_city),
    'districts', (select coalesce(jsonb_agg(name order by name), '[]') from cm_districts where is_active and lower(city) = lower(btrim(coalesce(_city, '')))));
end $$;

create or replace function public.cc_lookup(_phone text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare x jsonb := public.cc_ctx('cc_lookup'); d text := right(regexp_replace(coalesce(_phone, ''), '\D', '', 'g'), 9);
begin
  if length(d) < 9 then return jsonb_build_object('orders', 0); end if;
  return (select jsonb_build_object('orders', count(*),
      'last', (select jsonb_build_object('full_name', o.full_name, 'email', o.contact_email, 'city', o.city, 'district', o.district, 'address', o.address_details, 'at', o.created_at)
               from orders o where right(regexp_replace(o.contact_phone, '\D', '', 'g'), 9) = d order by o.created_at desc limit 1),
      'delivered', count(*) filter (where status = 'Livrée'), 'cancelled', count(*) filter (where status = 'Annulée'))
    from orders where right(regexp_replace(contact_phone, '\D', '', 'g'), 9) = d);
end $$;

create or replace function public.cc_quote(_lines jsonb, _city text, _district text, _agency uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare x jsonb := public.cc_ctx('cc_quote'); sub int := 0; l jsonb; q jsonb; heavy jsonb; fee int;
begin
  for l in select value from jsonb_array_elements(coalesce(_lines, '[]')) loop
    sub := sub + public.product_variant_price((l->>'productId')::uuid, nullif(l->>'color', ''), nullif(l->>'size', '')) * greatest(1, (l->>'quantity')::int);
  end loop;
  q := public.delivery_quote_base(_city, sub, _district, _agency);
  heavy := public.delivery_heavy_fee((select jsonb_agg(jsonb_build_object('productId', value->>'productId', 'qty', (value->>'quantity')::int)) from jsonb_array_elements(coalesce(_lines, '[]'))));
  fee := coalesce((q->>'fee')::int, 0) + coalesce((heavy->>'total')::int, 0);
  return q || jsonb_build_object('subtotal', sub, 'fee', fee, 'heavy', coalesce((heavy->>'total')::int, 0), 'total', sub + fee);
end $$;

create or replace function public.cc_log_call(_c jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare x jsonb := public.cc_ctx('cc_log_call'); id_ uuid; o text := coalesce(_c->>'outcome', 'renseignement');
begin
  if o not in ('renseignement', 'rappel', 'reclamation', 'sans_suite') then raise exception 'Résultat d''appel invalide.'; end if;
  if o = 'rappel' and nullif(_c->>'callback_at', '') is null then raise exception 'Indiquez quand rappeler le client.'; end if;
  insert into callcenter_calls (agent_id, user_id, caller_phone, caller_name, outcome, notes, callback_at)
  values (nullif(x->>'own', '')::uuid, auth.uid(), nullif(btrim(_c->>'phone'), ''), nullif(btrim(_c->>'name'), ''), o, nullif(btrim(_c->>'notes'), ''), nullif(_c->>'callback_at', '')::timestamptz)
  returning id into id_;
  return id_;
end $$;

create or replace function public.cc_callback_done(_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare x jsonb := public.cc_ctx('cc_callback_done');
begin
  update callcenter_calls set callback_done = true where id = _id and ((x->>'supervisor')::boolean or agent_id = nullif(x->>'own', '')::uuid);
end $$;

-- Commande prise au téléphone : déjà confirmée (l'agent vient de parler au client) ; bonus de création seulement
create or replace function public.cc_create_order(_c jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare x jsonb := public.cc_ctx('cc_create_order'); ag uuid := nullif(x->>'own', '')::uuid; a public.callcenter_agents;
  r jsonb; d jsonb := coalesce(_c->'details', '{}'); oid uuid; o public.orders; ph text; em text; cart uuid := nullif(_c->>'cartUser', '')::uuid;
begin
  ph := regexp_replace(coalesce(d->>'phone', ''), '\D', '', 'g');
  if ph ~ '^237' and length(ph) = 12 then ph := substr(ph, 4); end if;
  if ph !~ '^6\d{8}$' then raise exception 'Numéro du client invalide : 9 chiffres commençant par 6.'; end if;
  em := lower(btrim(coalesce(d->>'email', '')));
  if em <> '' and em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Adresse e-mail du client invalide.'; end if;
  if ag is not null then select * into a from callcenter_agents where id = ag; r := public.cc_rule(a); end if;
  perform set_config('amachia.as_guest', '1', true);
  oid := public.customer_checkout(coalesce(nullif(_c->>'requestKey', '')::uuid, gen_random_uuid()), _c->'lines',
    d || jsonb_build_object('guest', 'true', 'points', null, 'phone', '+237 ' || substr(ph, 1, 1) || ' ' || substr(ph, 2, 2) || ' ' || substr(ph, 4, 2) || ' ' || substr(ph, 6, 2) || ' ' || substr(ph, 8, 2), 'email', nullif(em, '')));
  perform set_config('amachia.as_guest', '', true);
  update orders set callcenter_agent_id = ag, callcenter_commission_kind = r->>'kind', callcenter_commission_value = (r->>'value')::numeric,
    traffic_channel = coalesce(traffic_channel, case when cart is not null then 'callcenter_panier' else 'callcenter' end),
    cc_confirmed_at = now(), cc_confirmed_agent = ag, cc_confirmed_user = auth.uid(),
    -- panier abandonné récupéré : la commande est rattachée au compte du client
    user_id = coalesce(user_id, cart), is_guest = cart is null
  where id = oid returning * into o;
  insert into callcenter_calls (agent_id, user_id, caller_phone, caller_name, outcome, notes, order_id)
  values (ag, auth.uid(), ph, nullif(btrim(d->>'fullName'), ''), 'commande', nullif(btrim(_c->>'notes'), ''), o.id);
  if cart is not null then
    insert into callcenter_cart_calls (agent_id, user_id, customer_id, outcome, note, order_id) values (ag, auth.uid(), cart, 'recupere', nullif(btrim(_c->>'notes'), ''), o.id);
  end if;
  return jsonb_build_object('id', o.id, 'order_number', o.order_number, 'total', o.total_fcfa, 'commission', public.callcenter_commission(o));
end $$;

-- ── Administration : vue d'ensemble, performance, réglages ──
create or replace function public.admin_callcenter_overview(_from date, _to date) returns jsonb
language plpgsql security definer set search_path = public as $$
declare f timestamptz := coalesce(_from, '2000-01-01')::timestamp at time zone 'Africa/Douala';
        t timestamptz := (coalesce(_to, (now() at time zone 'Africa/Douala')::date) + 1)::timestamp at time zone 'Africa/Douala';
begin
  perform public.admin_guard('admin_callcenter_overview');
  return jsonb_build_object(
    'settings', (select to_jsonb(s) from callcenter_settings s where id = 1),
    'totals', (select jsonb_build_object(
        'orders', count(*) filter (where callcenter_agent_id is not null),
        'delivered', count(*) filter (where callcenter_agent_id is not null and status = 'Livrée'),
        'pending', count(*) filter (where callcenter_agent_id is not null and status not in ('Livrée', 'Annulée')),
        'cancelled', count(*) filter (where callcenter_agent_id is not null and status = 'Annulée'),
        'revenue', coalesce(sum(total_fcfa) filter (where callcenter_agent_id is not null and status = 'Livrée'), 0),
        'revenue_pending', coalesce(sum(total_fcfa) filter (where callcenter_agent_id is not null and status not in ('Livrée', 'Annulée')), 0),
        'confirmed', count(*) filter (where cc_confirmed_agent is not null and callcenter_agent_id is null),
        'confirmed_delivered', count(*) filter (where cc_confirmed_agent is not null and callcenter_agent_id is null and status = 'Livrée'),
        'confirmed_revenue', coalesce(sum(total_fcfa) filter (where cc_confirmed_agent is not null and callcenter_agent_id is null and status = 'Livrée'), 0),
        'commission', coalesce(sum(public.callcenter_commission(o)) filter (where status = 'Livrée'), 0) + coalesce(sum(public.callcenter_confirm_bonus(o)) filter (where status = 'Livrée'), 0))
      from orders o where (callcenter_agent_id is not null or cc_confirmed_agent is not null) and created_at >= f and created_at < t),
    'to_confirm', (select count(*) from orders where cc_needs_confirm and cc_confirmed_at is null and status not in ('Annulée', 'Livrée') and coalesce(total_fcfa, 0) > 0),
    'due', (select coalesce(sum(public.callcenter_commission(o) + public.callcenter_confirm_bonus(o)) filter (where status = 'Livrée'), 0) from orders o where callcenter_agent_id is not null or cc_confirmed_agent is not null)
           - (select coalesce(sum(amount_fcfa), 0) from callcenter_payouts),
    'agents', (select coalesce(jsonb_agg(x order by x->>'full_name'), '[]') from (
      select to_jsonb(a) - 'created_by' || jsonb_build_object('rule', public.cc_rule(a), 'linked', a.user_id is not null,
        'orders', (select count(*) from orders o where o.callcenter_agent_id = a.id and created_at >= f and created_at < t),
        'delivered', (select count(*) from orders o where o.callcenter_agent_id = a.id and status = 'Livrée' and created_at >= f and created_at < t),
        'revenue', (select coalesce(sum(total_fcfa), 0) from orders o where o.callcenter_agent_id = a.id and status = 'Livrée' and created_at >= f and created_at < t),
        'confirmed', (select count(*) from orders o where o.cc_confirmed_agent = a.id and o.callcenter_agent_id is null and cc_confirmed_at >= f and cc_confirmed_at < t),
        'confirmed_delivered', (select count(*) from orders o where o.cc_confirmed_agent = a.id and o.callcenter_agent_id is null and status = 'Livrée' and cc_confirmed_at >= f and cc_confirmed_at < t),
        'commission', (select coalesce(sum(public.callcenter_commission(o)), 0) from orders o where o.callcenter_agent_id = a.id and status = 'Livrée' and created_at >= f and created_at < t)
                    + (select coalesce(sum(public.callcenter_confirm_bonus(o)), 0) from orders o where o.cc_confirmed_agent = a.id and status = 'Livrée' and cc_confirmed_at >= f and cc_confirmed_at < t),
        'calls', (select count(*) from callcenter_calls c where c.agent_id = a.id and created_at >= f and created_at < t),
        'earned_all', (select coalesce(sum(public.callcenter_commission(o)), 0) from orders o where o.callcenter_agent_id = a.id and status = 'Livrée')
                    + (select coalesce(sum(public.callcenter_confirm_bonus(o)), 0) from orders o where o.cc_confirmed_agent = a.id and status = 'Livrée'),
        'paid_all', (select coalesce(sum(amount_fcfa), 0) from callcenter_payouts p where p.agent_id = a.id)) as x
      from callcenter_agents a) s),
    'orders', (select coalesce(jsonb_agg(public.cc_order_json(o) || jsonb_build_object('agent', a.full_name, 'agent_code', a.agent_code) order by o.created_at desc), '[]')
      from (select * from orders where callcenter_agent_id is not null and created_at >= f and created_at < t order by created_at desc limit 200) o join callcenter_agents a on a.id = o.callcenter_agent_id),
    'payouts', (select coalesce(jsonb_agg(to_jsonb(p) || jsonb_build_object('agent', a.full_name) order by p.paid_at desc), '[]')
      from (select * from callcenter_payouts order by paid_at desc limit 100) p join callcenter_agents a on a.id = p.agent_id)
  );
end $$;

create or replace function public.admin_callcenter_performance(_agent uuid, _from date, _to date) returns jsonb
language plpgsql security definer set search_path = public as $$
declare f timestamptz := coalesce(_from, '2000-01-01')::timestamp at time zone 'Africa/Douala';
        t timestamptz := (coalesce(_to, (now() at time zone 'Africa/Douala')::date) + 1)::timestamp at time zone 'Africa/Douala'; a public.callcenter_agents;
begin
  perform public.admin_guard('admin_callcenter_performance');
  select * into a from callcenter_agents where id = _agent;
  if a.id is null then raise exception 'Agent introuvable.'; end if;
  return jsonb_build_object(
    'agent', to_jsonb(a) - 'created_by' || jsonb_build_object('rule', public.cc_rule(a)),
    'created', (select jsonb_build_object('orders', count(*), 'delivered', count(*) filter (where status = 'Livrée'), 'cancelled', count(*) filter (where status = 'Annulée'),
        'revenue', coalesce(sum(total_fcfa) filter (where status = 'Livrée'), 0), 'bonus', coalesce(sum(public.callcenter_commission(o)) filter (where status = 'Livrée'), 0))
      from orders o where callcenter_agent_id = a.id and created_at >= f and created_at < t),
    'confirmed', (select jsonb_build_object('orders', count(*), 'delivered', count(*) filter (where status = 'Livrée'), 'cancelled', count(*) filter (where status = 'Annulée'),
        'revenue', coalesce(sum(total_fcfa) filter (where status = 'Livrée'), 0), 'bonus', coalesce(sum(public.callcenter_confirm_bonus(o)) filter (where status = 'Livrée'), 0),
        'avg_minutes', round(avg(extract(epoch from cc_confirmed_at - created_at) / 60)))
      from orders o where cc_confirmed_agent = a.id and callcenter_agent_id is null and cc_confirmed_at >= f and cc_confirmed_at < t),
    'calls', (select jsonb_build_object('total', count(*), 'unreachable', count(*) filter (where outcome = 'injoignable'), 'cancel', count(*) filter (where outcome = 'annulation'),
        'info', count(*) filter (where outcome in ('renseignement', 'reclamation')))
      from callcenter_calls where agent_id = a.id and created_at >= f and created_at < t),
    'carts', (select jsonb_build_object('calls', count(*), 'recovered', count(*) filter (where outcome = 'recupere'),
        'recovered_value', coalesce((select sum(o.total_fcfa) from orders o where o.id in (select order_id from callcenter_cart_calls k2 where k2.agent_id = a.id and k2.outcome = 'recupere' and k2.created_at >= f and k2.created_at < t)), 0))
      from callcenter_cart_calls where agent_id = a.id and created_at >= f and created_at < t),
    'daily', (select coalesce(jsonb_agg(jsonb_build_object('day', d, 'created', cr, 'confirmed', cf, 'delivered', dl) order by d), '[]') from (
        select (g at time zone 'Africa/Douala')::date d,
          (select count(*) from orders where callcenter_agent_id = a.id and (created_at at time zone 'Africa/Douala')::date = (g at time zone 'Africa/Douala')::date) cr,
          (select count(*) from orders where cc_confirmed_agent = a.id and callcenter_agent_id is null and (cc_confirmed_at at time zone 'Africa/Douala')::date = (g at time zone 'Africa/Douala')::date) cf,
          (select count(*) from orders where (callcenter_agent_id = a.id or cc_confirmed_agent = a.id) and status = 'Livrée' and (coalesce(delivered_at, updated_at) at time zone 'Africa/Douala')::date = (g at time zone 'Africa/Douala')::date) dl
        from generate_series(greatest(f, t - interval '60 days'), t - interval '1 day', interval '1 day') g) s),
    'earned_all', (select coalesce(sum(public.callcenter_commission(o)), 0) from orders o where callcenter_agent_id = a.id and status = 'Livrée')
                + (select coalesce(sum(public.callcenter_confirm_bonus(o)), 0) from orders o where cc_confirmed_agent = a.id and status = 'Livrée'),
    'paid_all', (select coalesce(sum(amount_fcfa), 0) from callcenter_payouts where agent_id = a.id)
  );
end $$;

create or replace function public.admin_set_callcenter_options(_s jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare k text := _s->>'commission_kind'; v numeric := nullif(_s->>'commission_value', '')::numeric;
        ck text := _s->>'confirm_bonus_kind'; cv numeric := nullif(_s->>'confirm_bonus_value', '')::numeric; h int := nullif(_s->>'cart_min_hours', '')::int;
begin
  perform public.admin_guard('admin_set_callcenter_options');
  if k not in ('percent', 'fixed') or v is null or v < 0 or (k = 'percent' and v > 100) then raise exception 'Commission de création invalide.'; end if;
  if ck not in ('percent', 'fixed') or cv is null or cv < 0 or (ck = 'percent' and cv > 100) then raise exception 'Bonus de confirmation invalide.'; end if;
  if h is null or h < 0 or h > 168 then raise exception 'Délai des paniers abandonnés invalide (0 à 168 heures).'; end if;
  update callcenter_settings set commission_kind = k, commission_value = v, confirm_bonus_kind = ck, confirm_bonus_value = cv, cart_min_hours = h,
    confirm_required = coalesce((_s->>'confirm_required')::boolean, confirm_required), updated_at = now() where id = 1;
end $$;

-- Une commande confirmée par téléphone : visible comme telle dans la liste des commandes de l'admin
create or replace function public.admin_order_cc(_ids uuid[]) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_order_cc');
  return (select coalesce(jsonb_object_agg(o.id, jsonb_build_object('needs', o.cc_needs_confirm and o.cc_confirmed_at is null and o.status not in ('Annulée', 'Livrée'),
      'confirmed_at', o.cc_confirmed_at, 'by', coalesce(a.full_name, s.full_name), 'agent_order', o.callcenter_agent_id is not null)), '{}')
    from orders o left join callcenter_agents a on a.id = o.cc_confirmed_agent left join admin_staff s on s.user_id = o.cc_confirmed_user
    where o.id = any(_ids));
end $$;

insert into public.admin_fn_sections (fn, sections) values
  ('cc_claim', '{callcenter,callcenter_admin}'), ('cc_confirm', '{callcenter,callcenter_admin}'), ('cc_unreachable', '{callcenter,callcenter_admin}'),
  ('cc_cancel', '{callcenter,callcenter_admin}'), ('cc_cart_log', '{callcenter,callcenter_admin}'),
  ('cc_me', '{callcenter,callcenter_admin}'), ('cc_products', '{callcenter,callcenter_admin}'), ('cc_districts', '{callcenter,callcenter_admin}'),
  ('cc_lookup', '{callcenter,callcenter_admin}'), ('cc_quote', '{callcenter,callcenter_admin}'), ('cc_log_call', '{callcenter,callcenter_admin}'),
  ('cc_callback_done', '{callcenter,callcenter_admin}'), ('cc_create_order', '{callcenter,callcenter_admin}'),
  ('admin_callcenter_performance', '{callcenter_admin}'), ('admin_set_callcenter_options', '{callcenter_admin}'), ('admin_order_cc', '{commandes,callcenter_admin}')
on conflict (fn) do update set sections = excluded.sections;

revoke all on function public.cc_ctx(text, uuid), public.cc_pending_json(public.orders), public.callcenter_confirm_bonus(public.orders) from public, anon;
grant execute on function public.cc_me(uuid), public.cc_claim(uuid), public.cc_confirm(uuid, text), public.cc_unreachable(uuid, text), public.cc_cancel(uuid, text),
  public.cc_cart_log(uuid, text, text, timestamptz), public.admin_callcenter_performance(uuid, date, date), public.admin_set_callcenter_options(jsonb),
  public.admin_order_cc(uuid[]) to authenticated;
