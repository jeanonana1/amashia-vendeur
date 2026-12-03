# Amachia Insights — Phase 1 : collecte des données

## Ce qui est collecté (anonyme)
- **Recherches** (`search_events`) : terme brut et normalisé (minuscules, sans accents), terme de regroupement (synonymes),
  **nombre de résultats** (0 = « recherché mais introuvable »), filtre de catégorie, ville (déduite de l'adresse IP par Vercel,
  jamais l'IP elle-même), appareil, session aléatoire, produit cliqué ensuite et sa position, robot oui/non.
  Ignorées : moins de 2 caractères, frappes intermédiaires (seule la page de résultats compte), termes contenant un
  numéro de téléphone ou un e-mail.
- **Visites de produits** (`product_view_events`) : produit, produit de référence, catégorie, vendeur, source (recherche,
  catégorie, accueil…), ville, appareil, session. Une même session = 1 visite par produit sur 30 min. Exclus : robots
  (agents connus, absence de navigateur, plus de 120 événements en 10 min), vendeur sur ses propres produits, admins.

## Chemin des données
Navigateur (`src/lib/insights.ts`, envoi groupé `sendBeacon`) → route serveur `POST /api/insights` (site client, repère
les robots, ajoute ville et appareil) → fonction `insights_ingest` (protégée par le secret serveur `link_server`,
déjà utilisé par les liens courts). Le navigateur n'écrit jamais dans ces tables.

## Résumés et conservation
- `agg_search_daily` (jour × terme × ville) et `agg_view_daily` (jour × produit × ville), recalculés toutes les heures
  (jour en cours + veille) et chaque nuit (7 derniers jours) ; conservés sans limite.
- Données détaillées supprimées après **12 mois** (réglable dans l'admin).

## Admin
Analytics → **Insights : collecte** : chiffres du jour, recherches fréquentes, « recherchés mais introuvables »,
réglages (collecte, conservation, délai de dédoublonnage) et synonymes.

## Migration
`database/integration-insights-collecte.sql` (ajouts uniquement, appliquée en production après test en transaction annulée).

## Texte pour la politique de confidentialité
> **Statistiques de recherche et de consultation.** Pour améliorer Amachia et aider nos vendeurs à proposer les produits
> recherchés, nous enregistrons de façon anonyme les recherches effectuées sur le site (mots recherchés et nombre de
> résultats) et les fiches produits consultées, avec la ville approximative et le type d'appareil. Ces données ne sont
> associées ni à votre nom ni à votre compte : elles sont liées à un identifiant de session aléatoire. Les recherches
> contenant un numéro de téléphone ou une adresse e-mail ne sont jamais enregistrées. Les données détaillées sont
> supprimées au bout de 12 mois ; seules des statistiques globales sont conservées. Les vendeurs n'ont accès qu'à des
> statistiques agrégées, jamais à des données individuelles.

## Texte pour les conditions vendeurs
> Les statistiques de marché d'Amachia Insights sont calculées à partir de données agrégées et anonymes. Elles ne
> révèlent jamais les ventes, le chiffre d'affaires, les prix individuels ni les clients d'un autre vendeur.
> Les consultations d'un vendeur sur ses propres produits ne sont pas comptées.

---

# Phase 2 : Amachia Insights et Business AI

## Définitions
- **Vente définitive** : ligne livrée, commande non annulée, non remboursée, délai de réclamation écoulé (15 jours, réglable) ;
  une vente transférée à un autre vendeur compte pour le vendeur final uniquement.
- **Visite** et **recherche** : voir phase 1 (dédoublonnées, hors robots, hors vendeur propriétaire et admins).
- Regroupement par **produit de référence** (`catalog_refs`), toutes offres confondues.

## Résumés (les écrans ne lisent jamais les tables brutes)
`agg_search_daily`, `agg_view_daily` (phase 1), `agg_sales_daily` (jour × produit × ville), `agg_offer_daily` (offres en ligne,
vendeurs et fourchette de prix par produit de référence). Recalcul toutes les heures (`insights-rollup-hourly`) et chaque nuit.
Date de dernière mise à jour affichée sur chaque écran.

## Confidentialité
- Statistique produit / catégorie affichée seulement si **N vendeurs distincts** (3 par défaut) sont concernés.
- Jamais de nom de vendeur ; quantités des produits en **fourchettes** ; chiffre d'affaires exact seulement par catégorie (≥ N vendeurs).
- Le vendeur voit ses propres chiffres exacts (onglet « Ma boutique ») et la position de ses prix.
- Contrôle d'accès dans les fonctions SQL (`insights_*`) : un vendeur FREE ne reçoit pas les données PRO, même en appelant l'API.

## Formules
FREE 0, PRO 1 500, BUSINESS 3 000 FCFA/mois (table `insights_plans`, modifiables dans l'admin). Tant que « Insights payant »
est désactivé : Bêta gratuite (tout sauf Business AI). **Aucun paiement en ligne n'est branché** : activation manuelle par l'admin
après réception du paiement ; rappel 3 jours avant l'échéance, retour automatique à FREE.

## Business AI
Fonction serveur `insights-ai` (Gemini, fonction d'appel d'outils). Outils : `get_top_sales`, `get_searches`, `get_unmet_searches`,
`get_views`, `get_trending`, `get_competition`, `get_opportunities`, `get_my_shop_stats` — chacun appelle la fonction Insights
avec le jeton du vendeur (mêmes règles). Quota mensuel, limite par minute, cache 12 h par question et mise à jour des données,
coût suivi par vendeur. Variables : `AI_PROVIDER=gemini` (défaut), `AI_MODEL` (facultatif ; repli automatique sur d'autres
modèles Gemini en cas de surcharge), clé `GEMINI_API_KEY` (déjà configurée).

## Migrations
`integration-insights-phase2.sql` (ajouts uniquement, testée en transaction annulée puis appliquée).

## Scénario de test manuel
1. Espace vendeur → Insights : badge « Bêta gratuite », date de mise à jour, filtres (période, catégorie, ville) gardés dans l'adresse.
2. Onglets : états vides explicites tant qu'il y a moins de 3 vendeurs concernés.
3. Admin → Analytics → Insights : formules activer PRO pour un vendeur (1 mois, référence de paiement) → notification au vendeur,
   badge PRO. Activer « Insights payant » : un vendeur FREE voit Visites / Concurrence / Opportunités floutés.
4. Activer BUSINESS → onglet Business AI : poser « Quels produits devrais-je vendre ? » → réponse avec période, date de mise à jour,
   « Les chiffres » / « Mon conseil », et le détail des chiffres utilisés ; compteur de questions.
5. Opportunité / recherche introuvable → « Ajouter à ma boutique » ouvre la création de produit pré-remplie.
