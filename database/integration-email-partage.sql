-- =====================================================================================
-- Une même adresse e-mail pour l'espace client et l'espace vendeur.
-- account_email_kind : dit seulement si l'adresse a déjà un compte vendeur et/ou client
-- (+ le prénom, comme seller_account_hint). Aucune autre donnée n'est renvoyée.
-- Aucune donnée supprimée.
-- =====================================================================================
create or replace function public.account_email_kind(_email text)
returns jsonb language plpgsql stable security definer set search_path to 'public', 'auth' as $function$
declare uid uuid; m jsonb; confirmed boolean; seller boolean; customer boolean; fn text;
begin
  if coalesce(btrim(_email), '') = '' then return jsonb_build_object('exists', false); end if;
  select au.id, au.raw_user_meta_data, au.email_confirmed_at is not null into uid, m, confirmed
    from auth.users au where lower(au.email) = lower(btrim(_email)) and au.deleted_at is null limit 1;
  if uid is null then return jsonb_build_object('exists', false); end if;
  seller := exists (select 1 from seller_profiles sp where sp.id = uid) or coalesce(m->>'account_type', '') <> '';
  customer := m ? 'full_name' or coalesce(m->>'client_account', '') = 'true' or exists (select 1 from orders o where o.user_id = uid);
  select coalesce(nullif(sp.first_name, ''), m->>'first_name', split_part(coalesce(m->>'full_name', ''), ' ', 1))
    into fn from (select 1) x left join seller_profiles sp on sp.id = uid;
  return jsonb_build_object('exists', true, 'seller', seller, 'customer', customer or not seller, 'confirmed', confirmed, 'name', nullif(fn, ''));
end $function$;
revoke all on function public.account_email_kind(text) from public;
grant execute on function public.account_email_kind(text) to anon, authenticated;
