# Produit indisponible : réattribution automatique

Quand un livreur (ou le vendeur) signale qu'un article n'est plus disponible, Amachia cherche le même produit
chez un autre vendeur, transfère la ligne de commande et garde les soldes, commissions, factures et points justes.
Le client ne voit rien : il n'est contacté que par téléphone, par le service client, quand c'est nécessaire.

## Règles

| Situation | Ce qui se passe |
|---|---|
| Même produit de référence, même variante, même état, garantie ≥ | proposé en priorité (niveau 1) |
| Même produit, autre variante | niveau 2 : **appel du client obligatoire** avant confirmation |
| Produit similaire (même rayon, nom proche, prix ± 40 %) | niveau 3 : **appel du client obligatoire** |
| Le nouveau vendeur doit confirmer son stock | délai réglable (10 min) ; sans réponse ou refus → vendeur suivant |
| Prix du nouveau vendeur **plus élevé** que le prix payé par le client | fenêtre dans l'app livreur (infos + bouton « Appeler le vendeur ») : le vendeur accepte le prix du client ou on passe au suivant. Le client ne paie **jamais** de supplément |
| Prix du nouveau vendeur **plus bas** | validation automatique ; le vendeur est payé à son prix ; la différence est remboursée au client (admin → Remboursements mobiles). Paiement à la livraison : le client paie simplement moins |
| Aucun vendeur / client refuse / client injoignable | article annulé, remboursement intégral (paiement mobile) et appel d'information |
| Retard estimé > seuil (60 min) | appel d'information au client |

## Effets d'une réattribution (une seule transaction, `reassign_confirm`)

- l'ancienne ligne passe en « annulée » et `superseded` (jamais supprimée) ; une nouvelle ligne est créée pour le nouveau vendeur ;
- soldes : calculés à partir des lignes → la vente disparaît du solde en attente de l'ancien vendeur et apparaît chez le nouveau,
  commission recalculée sur le nouveau prix ; pénalité éventuelle dans `vendor_penalties` (déduite du solde disponible) ;
- totaux de la commande inchangés pour le client (`client_unit_price_fcfa`) ;
- stock décrémenté chez le nouveau vendeur, stock d'origine à 0 (rupture) ;
- facture : émise après livraison, au nom d'Amachia, avec le vendeur réel final de chaque article ;
- points : toujours attribués une seule fois, à la livraison de la commande ;
- journal complet dans `reassign_audit`.

## Base de données (projet vendeur, dossier `database/`, appliqué en production)

1. `integration-reattribution.sql` — produits de référence, réattributions, candidats, appels, remboursements, pénalités, paramètres, journal, moteur, tâche planifiée chaque minute (`reassign-tick`).
2. `integration-reattribution-photos.sql` — stockage des photos du livreur.
3. `integration-reattribution-vendeur.sql` — vue des commandes vendeur (transférée / perdue / stock confirmé), notifications en direct.
4. `integration-reattribution-fiches.sql` — produit de référence, état et garantie sur les fiches vendeur.
5. `integration-reattribution-admin.sql` — droits des pages admin.
6. `integration-reattribution-client.sql` — facture et retours au prix payé par le client.

Toutes les tables de réattribution sont **illisibles pour les clients** (règles d'accès : admin uniquement) ;
livreurs et vendeurs n'y accèdent que par des fonctions contrôlées.

## Écrans

- **App livreur** (fiche de la course) : bouton « Produit indisponible » par article (motif, photo obligatoire si abîmé / non conforme), suivi en direct, liste des vendeurs proposés, fenêtre de prix, nouvel itinéraire. Signalement gardé et renvoyé si le réseau coupe.
- **Site vendeur** : fenêtre « Nouvelle commande à confirmer » (compte à rebours, J'ai le produit / Je ne l'ai pas) et « Vous avez perdu une vente » (réapparaît tant qu'elle n'est pas lue), page « Ventes perdues » (taux de ruptures, contestation), boutons « Confirmer le stock » / « Je n'ai plus ce produit », bouton « En rupture », suggestion « Ce produit ressemble à X. Est-ce le même ? », état et garantie.
- **Admin → Commandes** : « Produits indisponibles » (tableau de bord, file d'appels avec script, détail, actions manuelles), « Remboursements mobiles », « Paramètres indisponibilités ». **Admin → Produits → Produits à vérifier**.

## Reconnaissance d'image (Google Gemini Embedding 2)

- Migration `integration-reconnaissance-image.sql` : pgvector, `product_image_embeddings` (768 dimensions, normalisées, modèle enregistré
  avec chaque empreinte, index HNSW, distance cosinus), file `image_embed_jobs` (nouvelles tentatives espacées : 2, 4, 8… min ; un 429 ne
  consomme pas d'essai), journal des appels `ai_usage_log`, état `image_ai_state`, tâche planifiée `image-embed` (chaque minute, lots de 5).
- Fonction serveur `supabase/functions/image-embed` (seule à lire la clé) : réduit les JPEG/PNG à 512 px (WebP envoyées telles quelles),
  appelle `models/{GEMINI_EMBEDDING_MODEL}:embedContent` avec `output_dimensionality: 768`.
  Mode `sweep` (file) et mode `match` (site vendeur, utilisateur connecté : photo → produits de référence proches).
- Utilisation : suggestion « Ce produit ressemble à X » (photo + nom), « produits similaires » (priorité 3) de la réattribution,
  « Produits à vérifier » de l'admin. L'image ne décide jamais seule : le vendeur ou l'admin confirme.
- Sans clé ou clé refusée : désactivation propre (message dans l'admin → Paramètres indisponibilités, et dans les journaux du serveur),
  les suggestions continuent par le nom. Changer de modèle : mettre `GEMINI_EMBEDDING_MODEL`, puis « Calculer les empreintes manquantes ».
- Palier gratuit puis payant : rien à modifier dans le code le jour où la facturation est activée sur la même clé.

## Variables d'environnement et secrets

| Nom | Où | Valeur |
|---|---|---|
| `GEMINI_API_KEY` | Supabase → Edge Functions → Secrets (et `.env.local` en local, jamais commité) | clé Google AI Studio |
| `GEMINI_EMBEDDING_MODEL` | Supabase → Edge Functions → Secrets (facultatif) | `gemini-embedding-2` par défaut |

## Paramètres à régler avant la mise en production (Admin → Paramètres indisponibilités)

Délais (stock 15 min, vendeur 10 min, client 30 min, 3 appels), retard maximal (60 min), nombre de vendeurs proposés (5),
écart de prix pour « similaire » (40 %), pénalité (0 FCFA par défaut), rémunération du détour (0 FCFA/km par défaut).

## Scénario de test manuel

1. Deux vendeurs publient le même produit ; le second accepte la suggestion « Ce produit ressemble à… » (ou Admin → Produits à vérifier → « C'est le même produit »).
2. Un client commande chez le premier vendeur ; un livreur accepte la course.
3. Dans l'app livreur : « Produit indisponible » → « Rupture de stock ». Le livreur voit « En attente de confirmation du vendeur ».
4. Le second vendeur voit la fenêtre « Nouvelle commande à confirmer » → « J'ai le produit ».
5. Livreur : « Confirmé – nouvel itinéraire ». Premier vendeur : fenêtre « Vous avez perdu une vente », vente en rouge dans ses commandes.
6. Côté client : la commande affiche toujours le même article, le même total et les statuts habituels.
7. Livraison → soldes : la vente compte chez le second vendeur (commission sur son prix), plus chez le premier ; points crédités une fois.
8. Si le second vendeur était moins cher : Admin → Remboursements mobiles → envoyer la différence et saisir la référence.
