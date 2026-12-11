-- Amachia Prime : renvoi du code de vérification limité à 2 fois par heure et par adresse e-mail
create or replace function public.net_resend_check(_email text, _consume boolean default true)
returns jsonb language plpgsql security definer set search_path = public as $$
declare k text := 'resend:' || md5(lower(btrim(coalesce(_email, '')))); n int; first_at timestamptz;
begin
  if coalesce(_email, '') !~* '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Adresse e-mail invalide.'; end if;
  select count(*), min(at) into n, first_at from network_rate where action = k and at > now() - interval '1 hour';
  if n >= 2 then
    return jsonb_build_object('ok', false, 'left', 0, 'next_at', first_at + interval '1 hour');
  end if;
  if _consume then insert into network_rate (uid, action) values (auth.uid(), k); n := n + 1; end if;
  return jsonb_build_object('ok', true, 'left', greatest(0, 2 - n), 'next_at', null);
end $$;
grant execute on function public.net_resend_check(text, boolean) to anon, authenticated;
