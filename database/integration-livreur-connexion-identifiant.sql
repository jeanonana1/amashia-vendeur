-- Connexion Prime : le livreur saisit SON NOM, SON IDENTIFIANT (LIV-XXXXXX) ou SON NUMÉRO, puis son mot de passe.
-- Cette fonction retrouve seulement l'adresse technique du compte (jamais de donnée personnelle) ; le mot de passe
-- reste vérifié par Supabase. Nom porté par plusieurs livreurs : on demande l'identifiant ou le numéro.
create table if not exists public.courier_login_lookups (id bigserial primary key, at timestamptz not null default now(), ident_hash text);
alter table public.courier_login_lookups enable row level security;
revoke all on public.courier_login_lookups from anon, authenticated;

create or replace function public.courier_login_email(_ident text) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare q text := btrim(coalesce(_ident, '')); d text; code text; n int; em text;
begin
  if length(q) < 3 or length(q) > 80 then return jsonb_build_object('error', 'Indiquez votre nom, votre identifiant ou votre numéro.'); end if;
  -- frein aux essais en série (toutes origines confondues)
  if (select count(*) from courier_login_lookups where at > now() - interval '1 minute') > 60 then
    return jsonb_build_object('error', 'Trop de tentatives : réessayez dans une minute.');
  end if;
  insert into courier_login_lookups (ident_hash) values (md5(lower(q)));
  d := regexp_replace(q, '\D', '', 'g'); if length(d) > 9 and d like '237%' then d := substr(d, 4); end if;
  code := upper(regexp_replace(q, '[^A-Za-z0-9]', '', 'g'));
  if code ~ '^LIV[A-Z0-9]{6}$' then
    select u.email into em from couriers c join auth.users u on u.id = c.user_id where c.courier_code = 'LIV-' || substr(code, 4) limit 1;
  elsif d ~ '^6\d{8}$' and length(regexp_replace(q, '[\d\s+().-]', '', 'g')) = 0 then
    select u.email into em from couriers c join auth.users u on u.id = c.user_id where right(regexp_replace(c.phone, '\D', '', 'g'), 9) = d limit 1;
    if em is null then em := 'l' || d || '@livreur.amashia.cm'; end if;
  else
    select count(*) into n from couriers c where c.user_id is not null and lower(regexp_replace(btrim(c.full_name), '\s+', ' ', 'g')) = lower(regexp_replace(q, '\s+', ' ', 'g'));
    if n > 1 then return jsonb_build_object('error', 'Plusieurs livreurs portent ce nom : utilisez votre identifiant (LIV-…) ou votre numéro.'); end if;
    select u.email into em from couriers c join auth.users u on u.id = c.user_id where lower(regexp_replace(btrim(c.full_name), '\s+', ' ', 'g')) = lower(regexp_replace(q, '\s+', ' ', 'g')) limit 1;
  end if;
  if em is null then return jsonb_build_object('error', 'Identifiant ou mot de passe incorrect.'); end if;
  return jsonb_build_object('email', em);
end $$;
revoke all on function public.courier_login_email(text) from public;
grant execute on function public.courier_login_email(text) to anon, authenticated;

-- nettoyage du journal des essais (garder 1 jour)
select cron.unschedule('courier-login-lookups-purge') where exists (select 1 from cron.job where jobname = 'courier-login-lookups-purge');
select cron.schedule('courier-login-lookups-purge', '41 4 * * *', $c$delete from public.courier_login_lookups where at < now() - interval '1 day'$c$);
