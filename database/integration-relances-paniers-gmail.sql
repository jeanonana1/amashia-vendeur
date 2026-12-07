-- Relances WhatsApp des paniers abandonnés + messagerie Gmail de l'admin (additif)

-- ── réglages des relances (un seul enregistrement) ──
create table if not exists public.cart_reminder_settings (
  id int primary key default 1 check (id = 1),
  template text not null default 'Bonjour {prenom} 👋, vous avez laissé {articles} dans votre panier Amachia ({total}). Vos articles vous attendent : {lien} — Paiement à la livraison, livraison rapide. Besoin d''aide ? Répondez à ce message.',
  min_hours int not null default 2 check (min_hours between 1 and 720),
  auto_enabled boolean not null default false,
  updated_at timestamptz not null default now()
);
insert into public.cart_reminder_settings(id) values (1) on conflict do nothing;
alter table public.cart_reminder_settings enable row level security;

-- ── journal des relances ──
create table if not exists public.cart_reminders (
  id bigserial primary key,
  user_id uuid not null,
  mode text not null check (mode in ('manual', 'auto')),
  phone text,
  message text,
  cart_value int,
  status text not null check (status in ('sent', 'failed')),
  error text,
  sent_by uuid,
  created_at timestamptz not null default now()
);
create index if not exists cart_reminders_user_idx on public.cart_reminders (user_id, created_at desc);
alter table public.cart_reminders enable row level security;

-- clients connectés dont le panier attend depuis au moins min_hours, sans commande depuis
create or replace function public.admin_abandoned_carts(_min_hours int default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare h int;
begin
  perform public.admin_guard('admin_abandoned_carts');
  select coalesce(_min_hours, min_hours) into h from cart_reminder_settings where id = 1;
  return jsonb_build_object(
    'settings', (select to_jsonb(s) from cart_reminder_settings s where id = 1),
    'stats', jsonb_build_object(
      'sent_30d', (select count(*) from cart_reminders where status = 'sent' and created_at > now() - interval '30 days'),
      'recovered_30d', (select count(distinct r.user_id) from cart_reminders r where r.status = 'sent' and r.created_at > now() - interval '30 days'
                          and exists (select 1 from orders o where o.user_id = r.user_id and o.created_at between r.created_at and r.created_at + interval '7 days' and o.status <> 'Annulée')),
      'recovered_value_30d', coalesce((select sum(o.total_fcfa) from orders o where o.status <> 'Annulée' and exists (select 1 from cart_reminders r where r.user_id = o.user_id and r.status = 'sent'
                          and r.created_at > now() - interval '30 days' and o.created_at between r.created_at and r.created_at + interval '7 days')), 0)),
    'carts', coalesce((
      with c as (
        select ci.user_id, max(ci.updated_at) last_at, sum(ci.quantity) qty,
               sum(ci.quantity * p.price_fcfa) value,
               jsonb_agg(jsonb_build_object('title', p.title, 'image', p.images->>0, 'price', p.price_fcfa, 'qty', ci.quantity, 'ref', p.ref_no, 'id', p.id) order by ci.updated_at desc) items
        from cart_items ci join products p on p.id = ci.product_id and p.is_published
        group by ci.user_id
      )
      select jsonb_agg(jsonb_build_object(
        'user_id', c.user_id, 'name', coalesce(pr.full_name, pr.email), 'phone', pr.phone, 'email', pr.email, 'city', pr.city,
        'last_at', c.last_at, 'qty', c.qty, 'value', c.value, 'items', c.items,
        'reminders', (select count(*) from cart_reminders r where r.user_id = c.user_id and r.status = 'sent' and r.created_at > c.last_at - interval '1 minute'),
        'last_reminder_at', (select max(r.created_at) from cart_reminders r where r.user_id = c.user_id and r.status = 'sent')
      ) order by c.value desc)
      from c join profiles pr on pr.id = c.user_id
      where c.last_at < now() - make_interval(hours => h)
        and not exists (select 1 from orders o where o.user_id = c.user_id and o.created_at > c.last_at)
    ), '[]'::jsonb)
  );
end $$;

create or replace function public.admin_save_cart_reminder_settings(_template text, _min_hours int, _auto boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_save_cart_reminder_settings');
  if length(coalesce(trim(_template), '')) < 20 then raise exception 'Le message est trop court.'; end if;
  update cart_reminder_settings set template = trim(_template), min_hours = greatest(1, least(720, coalesce(_min_hours, 2))), auto_enabled = coalesce(_auto, false), updated_at = now() where id = 1;
end $$;

create or replace function public.admin_log_cart_reminder(_user uuid, _mode text, _phone text, _message text, _value int, _status text, _error text default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_log_cart_reminder');
  insert into cart_reminders(user_id, mode, phone, message, cart_value, status, error, sent_by)
  values (_user, _mode, _phone, left(_message, 2000), _value, _status, left(_error, 300), auth.uid());
end $$;

-- ── messagerie Gmail (une boîte partagée par l'équipe admin) ──
create table if not exists public.admin_mailboxes (
  id uuid primary key default gen_random_uuid(),
  provider text not null default 'gmail',
  email text not null unique,
  refresh_token text not null,
  access_token text,
  token_expires_at timestamptz,
  connected_by uuid,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.admin_mailboxes enable row level security;
create table if not exists public.admin_mail_oauth_states (
  state text primary key,
  user_id uuid not null,
  return_to text,
  created_at timestamptz not null default now()
);
alter table public.admin_mail_oauth_states enable row level security;

-- vérification utilisée par la fonction serveur « gmail » (droits + double authentification)
create or replace function public.admin_mail_guard() returns uuid
language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_mail_guard');
  return auth.uid();
end $$;

revoke all on function public.admin_abandoned_carts(int) from public, anon;
revoke all on function public.admin_save_cart_reminder_settings(text, int, boolean) from public, anon;
revoke all on function public.admin_log_cart_reminder(uuid, text, text, text, int, text, text) from public, anon;
revoke all on function public.admin_mail_guard() from public, anon;
grant execute on function public.admin_abandoned_carts(int) to authenticated;
grant execute on function public.admin_save_cart_reminder_settings(text, int, boolean) to authenticated;
grant execute on function public.admin_log_cart_reminder(uuid, text, text, text, int, text, text) to authenticated;
grant execute on function public.admin_mail_guard() to authenticated;

insert into public.admin_fn_sections(fn, sections) values
  ('admin_abandoned_carts', array['marketing']), ('admin_save_cart_reminder_settings', array['marketing']), ('admin_log_cart_reminder', array['marketing']),
  ('admin_mail_guard', array['messagerie'])
on conflict (fn) do update set sections = excluded.sections;
