-- Gestionnaire de publicités Facebook + envoi des événements Amachia vers le pixel du vendeur (additif)
alter table public.orders add column if not exists meta_capi_sent_at timestamptz;

-- journal des événements envoyés à Facebook (pour afficher « reçus par Facebook » dans l'espace vendeur)
create table if not exists public.meta_capi_events (
  id bigserial primary key,
  seller_id uuid not null,
  event text not null,
  value_fcfa integer,
  ok boolean not null,
  error text,
  created_at timestamptz not null default now()
);
create index if not exists meta_capi_events_seller_idx on public.meta_capi_events (seller_id, created_at desc);
alter table public.meta_capi_events enable row level security;

-- Côté Amachia : ce que les visiteurs venus de Facebook ont réellement fait (visites, paniers, commandes, chiffre d'affaires),
-- au total et par campagne (utm_campaign = identifiant ou nom de la campagne Facebook), + événements envoyés à Facebook.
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
           (oi.unit_price_fcfa * coalesce(oi.quantity, 1) - coalesce(oi.discount_fcfa, 0)) as amount
    from order_items oi join orders o on o.id = oi.order_id
    where oi.seller_id = sid and oi.created_at >= _since and o.traffic_channel = 'facebook'
      and o.status <> 'Annulée' and oi.seller_status <> 'cancelled'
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
      'revenue', coalesce((select sum(amount) from ord), 0)),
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
revoke all on function public.seller_fb_amachia(timestamptz) from public, anon;
grant execute on function public.seller_fb_amachia(timestamptz) to authenticated;
