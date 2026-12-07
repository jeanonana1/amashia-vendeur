-- Relances automatiques : liste des paniers à relancer, lue par la fonction serveur « wa-cart » (service uniquement)
create or replace function public.cart_reminder_candidates(_min_hours int) returns jsonb
language sql stable security definer set search_path = public as $$
  with c as (
    select ci.user_id, max(ci.updated_at) last_at, sum(ci.quantity) qty, sum(ci.quantity * p.price_fcfa) value,
           jsonb_agg(jsonb_build_object('title', p.title, 'image', p.images->>0, 'ref', p.ref_no, 'id', p.id) order by ci.updated_at desc) items
    from cart_items ci join products p on p.id = ci.product_id and p.is_published
    group by ci.user_id
  )
  select coalesce(jsonb_agg(jsonb_build_object('user_id', c.user_id, 'name', coalesce(pr.full_name, pr.email), 'phone', pr.phone,
           'value', c.value, 'qty', c.qty, 'items', c.items, 'last_at', c.last_at,
           'reminders', (select count(*) from cart_reminders r where r.user_id = c.user_id and r.created_at > c.last_at - interval '1 minute'))), '[]'::jsonb)
  from c join profiles pr on pr.id = c.user_id
  where c.last_at < now() - make_interval(hours => _min_hours) and c.last_at > now() - interval '7 days'
    and not exists (select 1 from orders o where o.user_id = c.user_id and o.created_at > c.last_at);
$$;
revoke all on function public.cart_reminder_candidates(int) from public, anon, authenticated;
grant execute on function public.cart_reminder_candidates(int) to service_role;
-- tâche planifiée « cart-reminders-auto » (toutes les heures à :07) créée directement en base avec une clé secrète (non versionnée)
