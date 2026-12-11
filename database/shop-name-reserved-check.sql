-- Vérification du nom pendant la saisie : refuse « Amachia » / « Amashia » (fonction live + règle réservée)
CREATE OR REPLACE FUNCTION public.shop_name_check(_name text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare k text := public.shop_name_key(_name); n text := btrim(regexp_replace(coalesce(_name, ''), '\s+', ' ', 'g'));
  city text; sugg text[] := '{}'; c text;
begin
  if length(n) < 3 then return jsonb_build_object('available', false, 'reason', 'Le nom doit faire au moins 3 caractères.', 'suggestions', '[]'::jsonb); end if;
  if length(n) > 60 then return jsonb_build_object('available', false, 'reason', 'Le nom doit faire au plus 60 caractères.', 'suggestions', '[]'::jsonb); end if;
  -- nom de la plateforme réservé (sauf boutique qui le porte déjà)
  if public.shop_name_is_reserved(n) and not exists (select 1 from sellers s where s.owner_id = auth.uid() and s.name = n) then
    return jsonb_build_object('available', false, 'reserved', true, 'reason', 'Vous n''êtes pas autorisé à utiliser le nom « Amachia » (ou « Amashia ») : c''est le nom de la plateforme. Choisissez un autre nom pour votre boutique.', 'suggestions', '[]'::jsonb);
  end if;
  if not exists (select 1 from sellers s where public.shop_name_key(s.name) = k and s.owner_id is distinct from auth.uid()) then
    return jsonb_build_object('available', true, 'name', n, 'suggestions', '[]'::jsonb);
  end if;
  select coalesce(nullif(btrim(sp.city), ''), 'Cameroun') into city from seller_profiles sp where sp.id = auth.uid();
  foreach c in array array[n || ' ' || coalesce(city, 'Cameroun'), n || ' Shop', n || ' Store', n || ' 237', n || ' Officiel', 'La boutique ' || n, n || ' Market'] loop
    if not exists (select 1 from sellers s where public.shop_name_key(s.name) = public.shop_name_key(c) and s.owner_id is distinct from auth.uid()) then
      sugg := sugg || c;
    end if;
    exit when cardinality(sugg) >= 4;
  end loop;
  return jsonb_build_object('available', false, 'reason', 'Ce nom de boutique est déjà utilisé.', 'suggestions', to_jsonb(sugg));
end $function$;
