# Audit de sécurité — plateforme Amachia

Date : 17 décembre 2026 · Branche de travail : `security-hardening` (5 dépôts) · Base : projet Supabase `oawobzuyjkcnmaorqfmh`

## Périmètre réellement audité

| Élément | Constat |
|---|---|
| Sites | Client (amachia.com, TanStack Start + Nitro, sert aussi de serveur de paiement), Vendeur, Admin (TanStack Start), Prime (Vite statique), Application livreur Android (Vite + Capacitor). Pas de Next.js : l'équivalent des « server actions » est l'ensemble des fonctions de la base. |
| Base | 182 tables, **RLS activée sur toutes**, 85 tables sans aucune règle (inaccessibles directement, accès par fonctions contrôlées), 20 tables en lecture publique (catalogue, quartiers, réglages publics). 787 fonctions `SECURITY DEFINER`, dont 313 appelables sans connexion. |
| Fonctions serveur | 19 fonctions Supabase (Edge Functions), 16 sans vérification de jeton par Supabase. |
| Paiement | SasPay (MTN MoMo / Orange Money) — pas CamPay. |
| Stockage | 8 espaces : documents d'identité vendeurs / livreurs et justificatifs comptables privés ; images produits, catalogue et photos d'incident publics. |

## Ce qui a été vérifié et qui est sain

- RLS activée sur 100 % des tables ; aucune règle d'écriture ouverte à tous en dehors des candidatures d'emploi et du journal de diagnostic de l'application (contrôlé).
- Aucun secret dans le code ni dans l'historique (clé `service_role` uniquement côté serveur, aucun fichier `.env` commité).
- Rôles attribués côté serveur uniquement (table `user_roles` en lecture seule pour l'utilisateur, aucune colonne « rôle » modifiable).
- Espace admin : double authentification obligatoire et contrôle de section sur chaque fonction (`admin_guard`).
- Commandes : prix, remises, frais et totaux recalculés par la base (déclencheurs `order_item_price`, `order_totals`) ; rien n'est accepté du navigateur.
- Paiement SasPay : montant fixé par la base, signature HMAC du webhook vérifiée, statut revérifié auprès de SasPay, secret serveur haché (bcrypt), crédit ajouté une seule fois (idempotence testée).
- Descriptions des vendeurs nettoyées avant affichage (liste blanche de balises, aucun attribut) : pas de XSS stocké trouvé.
- Documents d'identité (vendeurs, livreurs) et justificatifs : espaces privés, accès limité au propriétaire et à l'équipe habilitée.

Aucune faille 🔴 critique (accès libre aux données ou faux paiement) n'a été trouvée.

## Failles trouvées (de la plus grave à la plus faible)

| ID | Cat. | Gravité | Emplacement | Explication et scénario | Correction | Statut |
|---|---|---|---|---|---|---|
| S-01 | C/D | 🟠 Élevée | Règles « Sellers manage own products » (`products`) et « Sellers manage own shop » (`sellers`) | Un vendeur peut écrire directement dans ses lignes, colonnes comprises. Scénario : il fixe la note de ses produits à 5/5, invente 10 000 ventes, s'attribue le badge Prime, gonfle ses abonnés ou **réactive sa boutique suspendue par Amachia**. | Déclencheurs de garde : ces colonnes ne sont modifiables que par les fonctions de la plateforme et les administrateurs. | Prête et testée (transaction annulée) — **en attente de votre confirmation** |
| S-02 | J | 🟠 Élevée | Dépendances | Capacitor Android 7.4.4 (contenu distant chargé avec l'origine de l'application), jsPDF 3 (injection dans les PDF), MapLibre (contournement de son nettoyage HTML), DOMPurify, sharp/undici/ws côté serveur client. | Mises à jour (Capacitor 7.6.11, jsPDF 4.2.1, Nitro 3 rc, corrections compatibles). Compilation des 5 sites vérifiée. | Corrigée sur la branche |
| S-03 | D | 🟡 Moyenne | `reviews` (insertion) + déclencheur `trg_review_moderation` | Un client peut publier un avis en se marquant lui-même « validé par l'admin », ce qui saute le filtre anti-liens (spam, liens frauduleux sur les fiches produits). | À l'insertion, `approved_by_admin` et la modération sont imposés par le serveur. | Prête — en attente de confirmation |
| S-04 | C | 🟡 Moyenne | `product_reports` (règles vendeur UPDATE / DELETE) | Le vendeur visé par un signalement peut le supprimer ou en réécrire le contenu : Amachia perd la trace des plaintes. | Le vendeur ne peut plus changer que le statut ; « Supprimer » devient « masquer de ma liste » (l'admin garde tout). | Prête — en attente de confirmation (site vendeur à publier en même temps) |
| S-05 | H | 🟡 Moyenne | Espaces de stockage (aucune limite de type ni de taille sauf 2) | N'importe quel compte peut déposer une page HTML ou un SVG piégé dans l'espace public des images produits (hameçonnage hébergé sur l'adresse Supabase) ou des fichiers géants. | Types autorisés (images, vidéos produits, PDF pour les documents) et tailles maximales par espace. Types réellement présents vérifiés avant. | Prête — en attente de confirmation |
| S-06 | I | 🟡 Moyenne | Configuration des 5 sites | Pas d'en-têtes de sécurité (sauf partiellement sur Prime) : pages intégrables dans un site piège (clickjacking), pas de HSTS ni de `nosniff`. | En-têtes ajoutés : HSTS, `nosniff`, `Referrer-Policy`, `Permissions-Policy`, `frame-ancestors` (le site client reste intégrable uniquement par l'admin pour la personnalisation). | Corrigée sur la branche |
| S-07 | G/K | 🟡 Moyenne | `checkout_account_exists`, `courier_login_email` | Énumération de comptes : la limite de tentatives repose sur un identifiant fourni par le navigateur (contournable) ; la première renvoie le prénom du titulaire d'un e-mail / numéro, la seconde l'adresse e-mail d'un livreur à partir de son nom. | Limite globale côté serveur ; ne plus renvoyer l'e-mail réel d'un livreur. | Prévue (lot 2) |
| S-08 | G | 🟡 Moyenne | Réglages Supabase Auth | Protection « mot de passe compromis » désactivée. | Réglage du tableau de bord Supabase. | **Action manuelle** |
| S-09 | G | 🟡 Moyenne | Fonction `courier-activate` | Mot de passe livreur de 6 caractères minimum. | 8 caractères avec lettres et chiffres. | Prévue (lot 2) |
| S-10 | A | 🔵 Faible | Droits SQL | `TRUNCATE` et droits d'écriture accordés par défaut aux rôles publics (bloqués par la RLS, mais `TRUNCATE` ne passe pas par la RLS). | Droits retirés (défense en profondeur). | Prête — en attente de confirmation |
| S-11 | A | 🔵 Faible | 55 fonctions | Chemin de recherche non fixé (détournement théorique par un objet homonyme). | Chemin fixé à `public, extensions`. | Prête — en attente de confirmation |
| S-12 | A | 🔵 Faible | Vue `seller_orders` | Vue à privilèges élevés (filtrée correctement sur le vendeur connecté) avec des droits d'écriture inutiles. | Vue en lecture seule. | Prête — en attente de confirmation |
| S-13 | C/I | 🔵 Faible | Fonctions serveur `compress-image`, `courier-push` (auto-test), `meta-capi`, `prime-app-release` ; CORS `*` | Appelables sans authentification : déclenchements abusifs (quota de compression, faux événements publicitaires). Aucune donnée personnelle exposée ; les identifiants requis sont impossibles à deviner. | Secret interne pour les appels de la base, CORS restreint. | Prévue (lot 2) |
| S-14 | H | 🔵 Faible | Espace `incident-photos` public | Photos de livraisons non remises en accès public (noms aléatoires impossibles à deviner). | Passage en privé avec liens signés. | Prévue (lot 2) |
| S-15 | A | 🔵 Faible | Extensions `pg_net`, `pg_trgm` dans le schéma public | Recommandation Supabase. | Déplacement risqué pour le fonctionnement : conservé. | Acceptée |
| S-16 | J | 🔵 Faible | zod, exceljs, uuid (admin / client) | Failles sans effet dans un navigateur (épuisement mémoire côté validation, archives zip lues sur disque). | Mise à jour majeure plus tard. | Acceptée |
| S-17 | B | 🔵 Faible | `google-services.json` (application livreur, ancienne application vendeur) | Clé Firebase visible : normal pour ce type de clé. | Restreindre la clé au paquet Android dans la console Google. | **Action manuelle** |

## Actions que vous seul pouvez faire

1. **Supabase → Authentication → Policies / Passwords** : activer « Leaked password protection » et une longueur minimale de 8 caractères.
2. **Supabase → Authentication → Sign In / Providers** : vérifier que « Anonymous sign-ins » est **désactivé** (aucun compte anonyme n'existe ; l'outil d'analyse Supabase le signale).
3. **Console Google Cloud** : restreindre la clé API Firebase aux applications Android `com.amachia.*`.
4. **Cloudflare** (recommandé) devant amachia.com : WAF, anti-DDoS, anti-robots.
5. Aucune clé n'a été trouvée exposée : **aucune clé à régénérer**.
