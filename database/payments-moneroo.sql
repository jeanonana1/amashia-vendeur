-- Deuxième agrégateur de paiement : Moneroo (https://docs.moneroo.io), à côté de SasPay.
-- Additif : par défaut tout reste sur SasPay. Le prestataire des NOUVEAUX paiements se choisit dans l'admin
-- (Paramètres → Paiements) ; un paiement déjà lancé reste suivi chez le prestataire qui l'a créé (payment_intents.provider).

alter table public.payment_settings add column if not exists provider text not null default 'saspay';
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'payment_settings_provider_check') then
    alter table public.payment_settings add constraint payment_settings_provider_check check (provider in ('saspay', 'moneroo'));
  end if;
end $$;

-- Réglages lus par le serveur du site (secret partagé), sans droit d'écriture
create or replace function public.payment_server_settings(_secret text) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $function$
begin
  if not payment_server_ok(_secret) then raise exception 'Accès refusé.' using errcode = '42501'; end if;
  return (select jsonb_build_object('provider', provider, 'online', online_payment_enabled) from payment_settings where id = 1);
end $function$;
revoke all on function public.payment_server_settings(text) from public;
grant execute on function public.payment_server_settings(text) to anon, authenticated, service_role;

-- Mise à jour d'un paiement par le serveur : le prestataire est fixé au premier envoi
create or replace function public.payment_server_update(_secret text, _id uuid, _patch jsonb) returns jsonb
language plpgsql security definer set search_path to 'public' as $function$
declare i payment_intents; st text := nullif(_patch ->> 'status', ''); pv text := nullif(_patch ->> 'provider', '');
begin
  if not payment_server_ok(_secret) then raise exception 'Accès refusé.' using errcode = '42501'; end if;
  select * into i from payment_intents where id = _id for update;
  if i.id is null then raise exception 'Paiement introuvable.'; end if;
  if i.status in ('paid', 'consumed', 'refunded') and st in ('created', 'pending', 'failed') then st := null; end if;
  if st is not null and st not in ('pending', 'paid', 'failed') then raise exception 'Statut invalide.'; end if;
  if pv is not null and pv not in ('saspay', 'moneroo') then raise exception 'Prestataire invalide.'; end if;
  update payment_intents set
    provider = case when pv is not null and provider_payment_id is null then pv else provider end,
    provider_payment_id = coalesce(provider_payment_id, nullif(_patch ->> 'provider_payment_id', '')),
    provider_reference = coalesce(nullif(_patch ->> 'provider_reference', ''), provider_reference),
    checkout_url = coalesce(nullif(_patch ->> 'checkout_url', ''), checkout_url),
    provider_note = coalesce(nullif(left(_patch ->> 'provider_note', 400), ''), provider_note),
    status = case when status = 'consumed' then status else coalesce(st, status) end,
    charged = coalesce(nullif(_patch ->> 'charged', '')::numeric::int, charged),
    net_amount = coalesce(nullif(_patch ->> 'net_amount', '')::numeric::int, net_amount),
    fee = coalesce(nullif(_patch ->> 'fee', '')::numeric::int, fee),
    failure_reason = case when st = 'failed' then left(coalesce(nullif(_patch ->> 'failure_reason', ''), nullif(_patch ->> 'provider_note', ''), 'Paiement refusé ou annulé'), 300) else failure_reason end,
    paid_at = case when st = 'paid' and paid_at is null then now() else paid_at end,
    updated_at = now()
  where id = _id returning * into i;
  if i.kind = 'prime' and i.status = 'paid' then perform prime_activate_paid(i.id); select * into i from payment_intents where id = _id; end if;
  if i.kind = 'credit' and i.status = 'paid' then perform credit_apply_paid(i.id); select * into i from payment_intents where id = _id; end if;
  return jsonb_build_object('id', i.id, 'status', i.status);
end $function$;

-- Admin : choix du prestataire
create or replace function public.admin_set_payment_settings(_d jsonb) returns void
language plpgsql security definer set search_path to 'public' as $function$
begin
  perform admin_guard('admin_set_payment_settings');
  if _d ? 'provider' and coalesce(_d ->> 'provider', '') not in ('saspay', 'moneroo') then raise exception 'Prestataire de paiement inconnu.'; end if;
  update payment_settings set
    require_full_payment = coalesce((_d ->> 'require_full_payment')::boolean, require_full_payment),
    require_cod_delivery_deposit = coalesce((_d ->> 'require_cod_delivery_deposit')::boolean, require_cod_delivery_deposit),
    online_payment_enabled = coalesce((_d ->> 'online_payment_enabled')::boolean, online_payment_enabled),
    provider = coalesce(nullif(_d ->> 'provider', ''), provider),
    updated_by = auth.uid(), updated_at = now()
  where id = 1;
  perform compta_log('modification', 'payment_settings', '1', _d);
end $function$;
