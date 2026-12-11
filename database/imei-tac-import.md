# Référentiel IMEI (TAC → marque)

Table `public.imei_tac` remplie le 11/12/2026 à partir de `tac_full.csv` du dépôt
https://github.com/MoazEb/tac-database (licence MIT) :
- 254 270 TAC (8 premiers chiffres de l'IMEI) avec marque et modèle ;
- écartés : fabricants génériques (Shenzhen, China…, modules industriels) et 11 TAC contradictoires.

Utilisé par `imei_brand_ok(imei, fabricant)` (migration `prime-imei-check.sql`) :
IMEI d'une autre marque que le téléphone → connexion refusée dans l'application Prime ; TAC inconnu → pas de blocage.
