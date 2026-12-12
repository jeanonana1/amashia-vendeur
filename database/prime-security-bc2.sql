-- Notes du client Amachia par numéro de commande (le site client ne manipule que le numéro). Additif.
create or replace function public.customer_courier_rating_n(_number text) returns jsonb language sql stable security definer set search_path = public as $$
  select public.customer_courier_rating(o.id) from orders o where o.order_number = btrim(coalesce(_number, '')) and o.user_id = auth.uid()
$$;
create or replace function public.customer_rate_courier_n(_number text, _stars int, _punctuality int default null, _behavior int default null, _parcel int default null, _comment text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare oid uuid;
begin
  select id into oid from orders where order_number = btrim(coalesce(_number, '')) and user_id = auth.uid();
  if oid is null then raise exception 'Commande introuvable.'; end if;
  return public.customer_rate_courier(oid, _stars, _punctuality, _behavior, _parcel, _comment);
end $$;
grant execute on function public.customer_courier_rating_n(text), public.customer_rate_courier_n(text, int, int, int, int, text) to authenticated;
revoke execute on function public.customer_courier_rating_n(text), public.customer_rate_courier_n(text, int, int, int, int, text) from anon;
