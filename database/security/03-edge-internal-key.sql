-- Audit de sécurité S-13 : les fonctions « compress-image » et « courier-push » (alertes de commande) étaient
-- appelables par n'importe qui. Elles exigent désormais une clé interne connue seulement de la base de données.
-- La clé est générée ici, au hasard, et rangée dans le coffre-fort chiffré de Supabase (Vault) : elle n'apparaît
-- ni dans le code, ni dans Git, ni dans les journaux. Les fonctions la vérifient via edge_internal_key_ok
-- (accessible uniquement avec la clé de service).
do $$ begin
  if not exists (select 1 from vault.secrets where name = 'edge_internal_key') then
    perform vault.create_secret(encode(extensions.gen_random_bytes(32), 'hex'), 'edge_internal_key', 'Clé des appels internes base → fonctions');
  end if;
end $$;

create or replace function public.edge_internal_headers() returns jsonb
language sql stable security definer set search_path = public, extensions as $$
  select jsonb_build_object('Content-Type', 'application/json',
    'x-internal-key', (select decrypted_secret from vault.decrypted_secrets where name = 'edge_internal_key' limit 1));
$$;
revoke all on function public.edge_internal_headers() from public, anon, authenticated;

create or replace function public.edge_internal_key_ok(_k text) returns boolean
language sql stable security definer set search_path = public, extensions as $$
  select coalesce(length(_k) = 64 and _k = (select decrypted_secret from vault.decrypted_secrets where name = 'edge_internal_key' limit 1), false);
$$;
revoke all on function public.edge_internal_key_ok(text) from public, anon, authenticated;
grant execute on function public.edge_internal_key_ok(text) to service_role;

create or replace function public.courier_feed_push() returns trigger
language plpgsql security definer set search_path to 'public' as $function$
begin
  if new.kind in ('new_order', 'taken', 'cancelled') and new.order_id is not null then
    perform net.http_post(
      url := 'https://oawobzuyjkcnmaorqfmh.supabase.co/functions/v1/courier-push',
      body := jsonb_build_object('order_id', new.order_id, 'kind', new.kind),
      headers := public.edge_internal_headers(),
      timeout_milliseconds := 5000);
  end if;
  return new;
exception when others then return new;
end $function$;

create or replace function public.storage_image_enqueue() returns trigger
language plpgsql security definer set search_path to 'public' as $function$
declare _id bigint;
begin
  if new.bucket_id <> 'product-images' or lower(new.name) !~ '\.(jpe?g|png|webp|avif)$' then return new; end if;
  -- photos « qualité maximale » (ex. photo d'en-tête de l'accueil vendeur) : jamais recompressées
  if new.name like '%/admin/qualite-max/%' then return new; end if;
  insert into image_compression_jobs (bucket, name, cache_control)
  values (new.bucket_id, new.name, new.metadata->>'cacheControl')
  on conflict (bucket, name) do nothing
  returning id into _id;
  if _id is not null then
    perform net.http_post(
      url := 'https://oawobzuyjkcnmaorqfmh.supabase.co/functions/v1/compress-image',
      body := jsonb_build_object('id', _id),
      headers := public.edge_internal_headers(),
      timeout_milliseconds := 10000);
  end if;
  return new;
exception when others then
  return new; -- la compression ne doit jamais bloquer un envoi d'image
end $function$;

select cron.schedule('compress-images', '*/10 * * * *', $c$
  select net.http_post(url := 'https://oawobzuyjkcnmaorqfmh.supabase.co/functions/v1/compress-image',
    body := '{"sweep": true}'::jsonb, headers := public.edge_internal_headers(), timeout_milliseconds := 10000)
  where exists (select 1 from public.image_compression_jobs where status in ('pending','failed','processing') and attempts < 5);
$c$);
select cron.schedule('frame-images', '*/15 * * * *', $c$
  select net.http_post(url := 'https://oawobzuyjkcnmaorqfmh.supabase.co/functions/v1/compress-image',
    body := '{"framing": true}'::jsonb, headers := public.edge_internal_headers(), timeout_milliseconds := 10000)
  where exists (select 1 from public.framing_missing(1));
$c$);
