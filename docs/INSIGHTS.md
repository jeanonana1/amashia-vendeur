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
