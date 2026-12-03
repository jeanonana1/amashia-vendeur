-- Photos des produits indisponibles (prises par le livreur). Noms de fichiers aléatoires, lecture publique (lien direct uniquement).
insert into storage.buckets (id, name, public) values ('incident-photos', 'incident-photos', true) on conflict (id) do nothing;
drop policy if exists "incident-photos: envoi livreur" on storage.objects;
create policy "incident-photos: envoi livreur" on storage.objects for insert to authenticated
  with check (bucket_id = 'incident-photos' and (storage.foldername(name))[1] = auth.uid()::text);
