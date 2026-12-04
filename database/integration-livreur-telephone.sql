-- =====================================================================================
-- Téléphone du livreur : modèle relevé automatiquement par l'application à la première connexion
-- (fabricant, modèle, version d'Android, identifiant de l'appareil), et IMEI saisi par le livreur
-- (Android interdit aux applications de lire l'IMEI depuis Android 10) — contrôlé (15 chiffres, clé de Luhn).
-- Ajouts uniquement.
-- =====================================================================================
create table if not exists public.courier_phones (
  id uuid primary key default gen_random_uuid(),
  courier_id uuid not null references public.couriers(id),
  device_id text not null,                 -- identifiant Android de l'appareil (propre à l'application)
  manufacturer text, model text, android text, app_build integer,
  imei text,
  first_seen_at timestamptz not null default now(),
  last_seen_at timestamptz not null default now(),
  is_first boolean not null default false,  -- téléphone de la première connexion
  unique (courier_id, device_id)
);
alter table public.courier_phones enable row level security;
drop policy if exists "admin lecture" on public.courier_phones;
create policy "admin lecture" on public.courier_phones for select using (public.is_admin());
revoke insert, update, delete on public.courier_phones from anon, authenticated;

create or replace function public.imei_valid(_v text) returns boolean
language plpgsql immutable as $$
declare d text := regexp_replace(coalesce(_v, ''), '\D', '', 'g'); s int := 0; x int;
begin
  if length(d) <> 15 then return false; end if;
  for i in 1..15 loop
    x := substr(d, i, 1)::int;
    if i % 2 = 0 then x := x * 2; if x > 9 then x := x - 9; end if; end if;
    s := s + x;
  end loop;
  return s % 10 = 0;
end $$;

-- appelée par l'application à chaque ouverture : enregistre le téléphone, indique si l'IMEI reste à saisir
create or replace function public.courier_register_phone(_info jsonb) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare c couriers := current_courier(); dev text := left(btrim(coalesce(_info->>'device_id', '')), 64); ph courier_phones;
begin
  if c.id is null then return jsonb_build_object('ok', false); end if;
  if dev = '' then return jsonb_build_object('ok', false); end if;
  insert into courier_phones (courier_id, device_id, manufacturer, model, android, app_build, is_first)
  values (c.id, dev, left(_info->>'manufacturer', 60), left(_info->>'model', 80), left(_info->>'android', 40), nullif(_info->>'build', '')::int,
    not exists (select 1 from courier_phones p where p.courier_id = c.id))
  on conflict (courier_id, device_id) do update set manufacturer = excluded.manufacturer, model = excluded.model, android = excluded.android,
    app_build = excluded.app_build, last_seen_at = now()
  returning * into ph;
  return jsonb_build_object('ok', true, 'imei_required', ph.imei is null);
end $$;

create or replace function public.courier_set_imei(_device_id text, _imei text) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare c couriers := current_courier(); d text := regexp_replace(coalesce(_imei, ''), '\D', '', 'g');
begin
  if c.id is null then raise exception 'Compte livreur non activé.'; end if;
  if not imei_valid(d) then raise exception 'IMEI invalide : il doit comporter 15 chiffres (composez *#06# pour l''afficher).'; end if;
  update courier_phones set imei = d where courier_id = c.id and device_id = left(_device_id, 64);
  if not found then raise exception 'Téléphone non enregistré : relancez l''application.'; end if;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.admin_courier_phones(_courier uuid default null) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
begin
  perform admin_guard('admin_courier_phones');
  return (select coalesce(jsonb_agg(jsonb_build_object('courier_id', p.courier_id, 'manufacturer', p.manufacturer, 'model', p.model, 'android', p.android,
      'device_id', p.device_id, 'imei', p.imei, 'first_seen_at', p.first_seen_at, 'last_seen_at', p.last_seen_at, 'is_first', p.is_first, 'app_build', p.app_build)
      order by p.courier_id, p.is_first desc, p.last_seen_at desc), '[]'::jsonb)
    from courier_phones p where _courier is null or p.courier_id = _courier);
end $$;

insert into public.admin_fn_sections (fn, sections) values ('admin_courier_phones', array['livreurs'])
on conflict (fn) do update set sections = excluded.sections;
revoke all on function public.imei_valid(text) from public;
grant execute on function public.imei_valid(text) to authenticated;
do $$ declare f text; begin
  foreach f in array array['courier_register_phone(jsonb)','courier_set_imei(text,text)','admin_courier_phones(uuid)'] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;
