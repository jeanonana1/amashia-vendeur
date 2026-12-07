-- Rentabilité des publicités Facebook (additif)
create table if not exists public.seller_ad_settings (
  owner_id uuid primary key references auth.users(id) on delete cascade,
  margin_pct numeric check (margin_pct is null or (margin_pct >= 0 and margin_pct <= 100)),
  updated_at timestamptz not null default now()
);
alter table public.seller_ad_settings enable row level security;

-- marge brute du vendeur : ce qu'il lui reste sur 100 FCFA vendus, après avoir payé la marchandise
create or replace function public.seller_set_ad_margin(_pct numeric) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'not_authenticated'; end if;
  if _pct is not null and (_pct < 0 or _pct > 100) then raise exception 'marge invalide'; end if;
  insert into seller_ad_settings(owner_id, margin_pct, updated_at) values (auth.uid(), _pct, now())
  on conflict (owner_id) do update set margin_pct = excluded.margin_pct, updated_at = now();
end $$;
revoke all on function public.seller_set_ad_margin(numeric) from public, anon;
grant execute on function public.seller_set_ad_margin(numeric) to authenticated;

create or replace function public.seller_fb_amachia(_since timestamptz) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare sid uuid; res jsonb;
begin
  select id into sid from sellers where owner_id = auth.uid();
  if sid is null then return null; end if;
  with ev as (
    select campaign, kind, visitor_id from shop_events
    where seller_id = sid and created_at >= _since and channel = 'facebook'
  ), ord as (
    select o.traffic_campaign as campaign, oi.order_id,
           (oi.unit_price_fcfa * coalesce(oi.quantity, 1) - coalesce(oi.discount_fcfa, 0)) as amount,
           coalesce(oi.commission_pct, 0) as pct
    from order_items oi join orders o on o.id = oi.order_id
    where oi.seller_id = sid and oi.created_at >= _since and o.traffic_channel = 'facebook'
      and o.status <> 'Annulée' and oi.seller_status <> 'cancelled' and not coalesce(oi.superseded, false)
  ), ev_c as (
    select campaign, count(distinct visitor_id) visitors, count(*) filter (where kind in ('shop','product')) visits, count(*) filter (where kind = 'cart') carts
    from ev where campaign is not null group by campaign
  ), ord_c as (
    select campaign, count(distinct order_id) orders, sum(amount) revenue from ord where campaign is not null group by campaign
  )
  select jsonb_build_object(
    'totals', jsonb_build_object(
      'visitors', (select count(distinct visitor_id) from ev),
      'visits', (select count(*) from ev where kind in ('shop','product')),
      'carts', (select count(*) from ev where kind = 'cart'),
      'orders', (select count(distinct order_id) from ord),
      'revenue', coalesce((select sum(amount) from ord), 0),
      'commission', coalesce((select round(sum(amount * pct / 100)) from ord), 0)),
    -- taux de commission habituel du vendeur (90 derniers jours), pour le calcul du seuil de rentabilité
    'commission_rate', coalesce((select round(avg(commission_pct), 2) from order_items where seller_id = sid and created_at > now() - interval '90 days'), 10),
    'margin_pct', (select margin_pct from seller_ad_settings where owner_id = auth.uid()),
    'campaigns', coalesce((select jsonb_agg(jsonb_build_object('campaign', coalesce(e.campaign, o.campaign),
        'visitors', coalesce(e.visitors, 0), 'visits', coalesce(e.visits, 0), 'carts', coalesce(e.carts, 0),
        'orders', coalesce(o.orders, 0), 'revenue', coalesce(o.revenue, 0)))
      from ev_c e full join ord_c o on o.campaign = e.campaign), '[]'::jsonb),
    'sent', coalesce((select jsonb_object_agg(event, n) from (select event, count(*) n from meta_capi_events where seller_id = sid and ok and created_at >= _since group by event) x), '{}'::jsonb),
    'last_sent_at', (select max(created_at) from meta_capi_events where seller_id = sid and ok),
    'last_error', (select error from meta_capi_events where seller_id = sid and not ok and created_at > now() - interval '1 day' order by created_at desc limit 1)
  ) into res;
  return res;
end $$;
