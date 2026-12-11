-- Nom de boutique réservé : aucun vendeur ne peut utiliser « Amachia » / « Amashia » (ni ses variantes).
-- Additif. Les noms déjà en place restent tels quels ; seule la plateforme (transaction marquée) peut les poser.

create or replace function public.shop_name_is_reserved(_name text)
returns boolean language sql immutable set search_path = public as $$
  -- texte normalisé : mots collés séparés (MonAmachia → Mon Amachia), minuscules, sans accents, chiffres « déguisés » (4→a, 1→i, 0→o…), lettres répétées réduites
  with n as (
    select regexp_replace(
             translate(lower(regexp_replace(coalesce(_name, ''), '([a-z])([A-Z])', '\1 \2', 'g')),
               'àáâãäåèéêëìíîïòóôõöùúûüçñ0134@$5', 'aaaaaaeeeeiiiiooooouuuucnoieaass'),
             '([a-z])\1+', '\1', 'g') as t
  )
  select
    -- un mot qui commence par le nom (Amachia, Boutique Amashia, AmachiaShop…)
    regexp_replace(t, '[^a-z]+', ' ', 'g') ~ '(^| )am+a(sh|ch|sch|s|x|c)h?i+a'
    -- ou le nom écrit lettre par lettre (A.m.a.c.h.i.a, Am achia…), en tête du nom
    or regexp_replace(regexp_replace(t, '[^a-z]', '', 'g'), '([a-z])\1+', '\1', 'g') ~ '^am+a(sh|ch|sch|s|x|c)h?i+a'
  from n
$$;
grant execute on function public.shop_name_is_reserved(text) to anon, authenticated;

create or replace function public.trg_shop_name_reserved()
returns trigger language plpgsql set search_path = public as $$
declare v_new text; v_old text;
begin
  if coalesce(current_setting('amachia.allow_reserved_name', true), '') = 'on' then return new; end if;
  if tg_table_name = 'seller_profiles' then
    v_new := new.shop_name; v_old := case when tg_op = 'UPDATE' then old.shop_name end;
  else
    v_new := new.name; v_old := case when tg_op = 'UPDATE' then old.name end;
  end if;
  if v_new is distinct from v_old and public.shop_name_is_reserved(v_new) then
    raise exception 'Vous n''êtes pas autorisé à utiliser le nom « Amachia » (ou « Amashia ») : c''est le nom de la plateforme. Choisissez un autre nom pour votre boutique.'
      using errcode = 'P0001';
  end if;
  return new;
end $$;

drop trigger if exists seller_profiles_name_reserved on public.seller_profiles;
create trigger seller_profiles_name_reserved before insert or update of shop_name on public.seller_profiles
  for each row execute function public.trg_shop_name_reserved();
drop trigger if exists sellers_name_reserved on public.sellers;
create trigger sellers_name_reserved before insert or update of name on public.sellers
  for each row execute function public.trg_shop_name_reserved();

-- Boutique de la plateforme : J.store devient « Amachia Official » (demande du propriétaire)
do $$
begin
  perform set_config('amachia.allow_reserved_name', 'on', true);
  update public.seller_profiles set shop_name = 'Amachia Official' where id = '2f585979-fad5-402b-9452-9739c791641b' and shop_name = 'J.store';
  update public.sellers set name = 'Amachia Official' where id = 'c22a5803-a552-4497-8fe2-82b5aea03de2' and name = 'J.store';
  perform set_config('amachia.allow_reserved_name', '', true);
end $$;
