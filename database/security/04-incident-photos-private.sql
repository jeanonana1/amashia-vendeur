-- Audit de sécurité S-14 : les photos d'incident des livreurs (produit indisponible, colis abîmé…) étaient publiques.
-- Le dossier devient privé : seule l'équipe Amachia (section « Commandes ») et le livreur qui a envoyé la photo
-- peuvent la voir, via des liens temporaires. Aucune photo n'est supprimée (le dossier était vide au moment du passage).
update storage.buckets set public = false where id = 'incident-photos';

drop policy if exists "incident-photos: equipe et livreur lisent" on storage.objects;
create policy "incident-photos: equipe et livreur lisent" on storage.objects for select to authenticated
  using (bucket_id = 'incident-photos' and (public.staff_can('commandes') or (storage.foldername(name))[1] = (auth.uid())::text));
