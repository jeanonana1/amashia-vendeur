-- Réseaux sociaux d'Amachia : gérés dans l'admin, affichés dans le pied de page du site client (additif)
create table if not exists public.social_links (
  id uuid primary key default gen_random_uuid(),
  network text not null,          -- facebook, instagram, tiktok, whatsapp, youtube, x, linkedin, snapchat, telegram, pinterest, threads, autre
  label text,                     -- nom affiché (utile pour « autre »)
  url text not null check (url ~* '^(https?://|mailto:|tel:)'),
  sort integer not null default 0,
  is_published boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.social_links enable row level security;
drop policy if exists social_links_public_read on public.social_links;
create policy social_links_public_read on public.social_links for select to anon, authenticated using (is_published);
grant select on public.social_links to anon, authenticated;

create or replace function public.admin_social_links() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_social_links');
  return coalesce((select jsonb_agg(to_jsonb(s) order by s.sort, s.created_at) from social_links s), '[]'::jsonb);
end $$;

create or replace function public.admin_save_social_link(_id uuid, _network text, _label text, _url text, _published boolean, _sort integer default null) returns uuid
language plpgsql security definer set search_path = public as $$
declare rid uuid; u text := trim(coalesce(_url, ''));
begin
  perform public.admin_guard('admin_save_social_link');
  if coalesce(trim(_network), '') = '' then raise exception 'Choisissez un réseau social.'; end if;
  if u !~* '^(https?://|mailto:|tel:)' then u := 'https://' || regexp_replace(u, '^/+', ''); end if;
  if length(u) < 12 then raise exception 'Lien invalide.'; end if;
  if _id is null then
    insert into social_links(network, label, url, is_published, sort)
    values (lower(trim(_network)), nullif(trim(_label), ''), u, coalesce(_published, false), coalesce(_sort, (select coalesce(max(sort), 0) + 1 from social_links)))
    returning id into rid;
  else
    update social_links set network = lower(trim(_network)), label = nullif(trim(_label), ''), url = u, is_published = coalesce(_published, is_published),
      sort = coalesce(_sort, sort), updated_at = now() where id = _id returning id into rid;
    if rid is null then raise exception 'Lien introuvable.'; end if;
  end if;
  return rid;
end $$;

create or replace function public.admin_delete_social_link(_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform public.admin_guard('admin_delete_social_link');
  delete from social_links where id = _id;
end $$;

revoke all on function public.admin_social_links() from public, anon;
revoke all on function public.admin_save_social_link(uuid, text, text, text, boolean, integer) from public, anon;
revoke all on function public.admin_delete_social_link(uuid) from public, anon;
grant execute on function public.admin_social_links() to authenticated;
grant execute on function public.admin_save_social_link(uuid, text, text, text, boolean, integer) to authenticated;
grant execute on function public.admin_delete_social_link(uuid) to authenticated;

insert into public.admin_fn_sections(fn, sections) values
  ('admin_social_links', array['personnalisation']), ('admin_save_social_link', array['personnalisation']), ('admin_delete_social_link', array['personnalisation'])
on conflict (fn) do update set sections = excluded.sections;
