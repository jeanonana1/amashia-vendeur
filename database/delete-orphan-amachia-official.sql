-- Suppression de la boutique « Amachia Official » sans vendeur (4dd2ff86…), à la demande du propriétaire.
-- Boutique supprimée ; ses 29 produits sont retirés du site mais conservés pour l'historique
-- des 22 commandes, factures et comptabilité.
-- Références qui empêchaient la suppression :
--  * une tentative de réattribution ÉCHOUÉE proposait cette boutique : la proposition est effacée de la fiche (historique gardé) ;
--  * une offre de réattribution expirée adressée à cette boutique : supprimée ;
--  * 4 lignes de suivi de copies de test : supprimées.
update public.products set is_published = false where seller_id = '4dd2ff86-ec87-4b54-96e5-40597f9339e2';
update public.order_item_reassignments set new_seller_id = null, new_product_id = null
  where new_seller_id = '4dd2ff86-ec87-4b54-96e5-40597f9339e2' and status = 'failed';
delete from public.reassignment_candidates where seller_id = '4dd2ff86-ec87-4b54-96e5-40597f9339e2' and status = 'timeout';
delete from public.test_product_copies where seller_id = '4dd2ff86-ec87-4b54-96e5-40597f9339e2';
delete from public.sellers where id = '4dd2ff86-ec87-4b54-96e5-40597f9339e2' and owner_id is null and name = 'Amachia Official';
