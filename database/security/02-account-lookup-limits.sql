-- Audit de sécurité S-07a : « Ce compte existe-t-il ? » (page de commande).
-- Avant : limite de 20 essais / heure par identifiant de visiteur… fourni par le navigateur (donc contournable).
-- Après : en plus, limites côté serveur qui ne dépendent pas du navigateur :
--   • 5 essais / heure pour une même adresse e-mail ou un même numéro ;
--   • 300 essais / heure au total (tous visiteurs confondus).
-- Ajout seulement (une colonne), aucune donnée supprimée en dehors du nettoyage déjà existant (> 1 jour).
alter table public.account_lookups add column if not exists target text;
create index if not exists account_lookups_at_idx on public.account_lookups (at);
create index if not exists account_lookups_target_idx on public.account_lookups (target, at);

create or replace function public.checkout_account_exists(_email text, _phone text, _visitor text)
 returns jsonb language plpgsql security definer set search_path to 'public'
as $function$
declare e text := lower(btrim(coalesce(_email, ''))); p text := right(regexp_replace(coalesce(_phone, ''), '\D', '', 'g'), 9);
  v text := left(coalesce(_visitor, ''), 64); t text; uid uuid; by_ text; fname text;
begin
  t := md5(e || '|' || p);
  if (select count(*) from account_lookups where at > now() - interval '1 hour') >= 300
     or (select count(*) from account_lookups where target = t and at > now() - interval '1 hour') >= 5
     or (select count(*) from account_lookups where visitor = v and at > now() - interval '1 hour') >= 20 then
    return jsonb_build_object('exists', false, 'limited', true);
  end if;
  insert into account_lookups (visitor, target) values (v, t);
  delete from account_lookups where at < now() - interval '1 day';
  if e ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    select id into uid from auth.users where lower(email) = e limit 1;
    if uid is not null then by_ := 'email'; end if;
  end if;
  if uid is null and length(p) = 9 then
    select id into uid from profiles where right(regexp_replace(coalesce(phone, ''), '\D', '', 'g'), 9) = p limit 1;
    if uid is null then
      select id into uid from auth.users where right(regexp_replace(coalesce(phone, raw_user_meta_data->>'phone', ''), '\D', '', 'g'), 9) = p limit 1;
    end if;
    if uid is not null then by_ := 'phone'; end if;
  end if;
  if uid is null then return jsonb_build_object('exists', false); end if;
  select coalesce(nullif(btrim(pr.full_name), ''), nullif(btrim(u.raw_user_meta_data->>'full_name'), '')) into fname
    from auth.users u left join profiles pr on pr.id = u.id where u.id = uid;
  -- seul le prénom est renvoyé (jamais le nom de famille, l'e-mail ni le téléphone)
  return jsonb_build_object('exists', true, 'by', by_, 'first_name', nullif(split_part(coalesce(fname, ''), ' ', 1), ''));
end $function$;
