-- MODÈLE ÉCONOMIQUE — Étape 3 : statut des livreurs. Externe = inscrit lui-même sur le site Prime (indépendant ou entreprise) ;
-- interne = ajouté depuis l'espace admin (jamais un choix à l'inscription). Contrat des internes : salaire de base + prime par course.
alter table public.couriers add column if not exists driver_type text;
update public.couriers set driver_type = case when network_kind is null then 'interne' else 'externe' end where driver_type is null;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'couriers_driver_type_chk') then
    alter table public.couriers add constraint couriers_driver_type_chk check (driver_type in ('externe', 'interne'));
  end if;
end $$;

-- attribué automatiquement : ajouté par l'admin (pas de compte réseau) = interne, inscrit sur le site = externe
create or replace function public.couriers_driver_type_auto() returns trigger language plpgsql as $$
begin
  if tg_op = 'INSERT' or new.network_kind is distinct from old.network_kind then
    new.driver_type := case when new.network_kind is null then 'interne' else 'externe' end;
  end if;
  return new;
end $$;
drop trigger if exists couriers_driver_type_auto on public.couriers;
create trigger couriers_driver_type_auto before insert or update of network_kind on public.couriers for each row execute function public.couriers_driver_type_auto();

create table if not exists public.internal_contracts (
  courier_id uuid primary key references public.couriers(id) on delete cascade,
  base_salary int not null default 0 check (base_salary >= 0),
  bonus_per_course int check (bonus_per_course is null or bonus_per_course >= 0), -- vide = prime par défaut des réglages
  start_date date not null default current_date,
  end_date date,
  notes text,
  updated_by uuid,
  updated_at timestamptz not null default now()
);
alter table public.internal_contracts enable row level security;

create or replace function public.admin_courier_contract(_courier uuid, _c jsonb default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare c couriers; k internal_contracts; def int;
begin
  perform public.admin_guard('admin_courier_contract');
  select * into c from couriers where id = _courier;
  if c.id is null then raise exception 'Livreur introuvable.'; end if;
  select internal_bonus into def from prime_pricing where id = 1;
  if _c is not null then
    if c.driver_type <> 'interne' then raise exception 'Seuls les livreurs internes ont un contrat avec salaire.'; end if;
    if coalesce((_c->>'base_salary')::int, 0) < 0 or coalesce((_c->>'base_salary')::int, 0) > 5000000 then raise exception 'Salaire de base invalide.'; end if;
    if nullif(_c->>'bonus_per_course', '') is not null and ((_c->>'bonus_per_course')::int < 0 or (_c->>'bonus_per_course')::int > 100000) then raise exception 'Prime par course invalide.'; end if;
    insert into internal_contracts (courier_id, base_salary, bonus_per_course, start_date, end_date, notes, updated_by, updated_at)
    values (c.id, coalesce((_c->>'base_salary')::int, 0), nullif(_c->>'bonus_per_course', '')::int, coalesce(nullif(_c->>'start_date', '')::date, current_date),
      nullif(_c->>'end_date', '')::date, nullif(left(btrim(coalesce(_c->>'notes', '')), 500), ''), auth.uid(), now())
    on conflict (courier_id) do update set base_salary = excluded.base_salary, bonus_per_course = excluded.bonus_per_course, start_date = excluded.start_date,
      end_date = excluded.end_date, notes = excluded.notes, updated_by = excluded.updated_by, updated_at = now();
    -- la prime par course sert aussi de rémunération par livraison marketplace
    update couriers set pay_per_delivery = coalesce(nullif(_c->>'bonus_per_course', '')::int, def) where id = c.id;
    perform public.net_log('courier_contract_save', 'courier', c.id, null);
  end if;
  select * into k from internal_contracts where courier_id = c.id;
  return jsonb_build_object('driver_type', c.driver_type, 'default_bonus', def,
    'contract', case when k.courier_id is null then null else jsonb_build_object('base_salary', k.base_salary, 'bonus_per_course', k.bonus_per_course,
      'start_date', k.start_date, 'end_date', k.end_date, 'notes', k.notes, 'updated_at', k.updated_at) end);
end $$;
revoke all on function public.admin_courier_contract(uuid, jsonb) from public, anon;
grant execute on function public.admin_courier_contract(uuid, jsonb) to authenticated;
insert into public.admin_fn_sections(fn, sections) values ('admin_courier_contract', array['livreurs'])
  on conflict (fn) do update set sections = excluded.sections;
