# #5072 option (c) — étape 1 : le compte de la flotte n'est plus superutilisateur

**Appliqué le 2026-12-11 à 06:57:18Z** sur `postgres_production` (PostgreSQL 18.7) par la lane `myia-ai-01:postgres`.

**Fondement** : décision du user du 2026-12-06 22:28Z (« OK pour la reco »), relayée sur `roo-extensions#5072`
(commentaire `7470169332`) : **(c) d'abord** — chaque siège utilise un identifiant dédié, nominatif, à privilèges
minimaux, pas de compte partagé, pas de superutilisateur pour les lanes ; **ensuite (b)** — réseau privé.
La création des rôles appartient à la lane propriétaire du serveur.

L'essai à blanc du 05/12 est dans [`security-option-c-dryrun.md`](security-option-c-dryrun.md). La suite —
rôles dédiés par siège, puis (b) — est dans [`security-5072-roles-dedies.md`](security-5072-roles-dedies.md).

## Ce qui a changé

| Objet | Avant | Après |
|---|---|---|
| Rôle d'oid 10 (créé par `initdb`) | `unified_store`, superutilisateur, mot de passe de la flotte | `store_admin`, superutilisateur, **mot de passe régénéré** |
| Rôle `unified_store` | le même que ci-dessus | un **nouveau** rôle : `LOGIN`, `NOSUPERUSER`, `NOCREATEDB`, `NOCREATEROLE`, `NOREPLICATION`, `NOBYPASSRLS`, **même mot de passe** qu'avant |
| 11 tables et 3 séquences du schéma `public` | propriété de l'oid 10 | inchangé : propriété de `store_admin` |
| Droits de `unified_store` | tout (superutilisateur) | `USAGE` sur le schéma `public` (pas `CREATE`) ; `SELECT, INSERT, UPDATE, DELETE` sur les tables (pas `TRUNCATE`) ; `USAGE, SELECT` sur les séquences |
| Tables créées plus tard | — | couvertes : `ALTER DEFAULT PRIVILEGES FOR ROLE store_admin IN SCHEMA public` accorde les mêmes droits à `unified_store` |
| Base `unified_store` | propriétaire : oid 10 | propriétaire : `store_admin` |

Le mot de passe de `store_admin` est dans `myia_postgres/.env` (ignoré par git), ligne `STORE_ADMIN_PASSWORD=`.
Il n'est ni dans git, ni sur un tableau de bord, ni dans un journal de session.

## Ce qui n'a pas changé

- Les 9 sièges : même nom de rôle, même mot de passe, aucune chaîne de connexion à modifier.
- `pg_hba.conf`, `ssl`, le script de sauvegarde (il `pg_dump` toujours en tant que `unified_store`), le healthcheck.
- Aucune session n'a été terminée.

## Pourquoi des droits accordés, et non la propriété des tables

L'état approuvé est un rôle nominatif par siège. Plusieurs rôles ne peuvent pas être propriétaires d'une même
table : la forme finale est donc « les tables appartiennent au compte d'administration, les sièges reçoivent des
droits ». Donner la propriété à un rôle de flotte partagé (variante testée le 05/12) aurait obligé à une seconde
migration de propriété ensuite.

## Ce qui a été vérifié, et quand

| Quand | Vérification | Résultat |
|---|---|---|
| 06:38Z, production, lecture seule | préconditions du script | 6/6 — conversations 17 688 ≥ plancher 15 000, 0 transaction longue, 0 attente de verrou, authentification du rôle de flotte par mot de passe en TLS |
| avant, conteneur jetable portant le schéma réel de production | `check`, `apply`, `probe`, `apply` une seconde fois, `rollback` avec une session ouverte, `apply` depuis l'état initial | `apply` 8/8 ; `probe` 21/21 ; ré-application refusée ; `rollback` 3/3 et rôles identiques à la référence ; sauvegarde quotidienne produite par le rôle de flotte : 11 tables sur 11, restaurée par `store_admin` |
| 06:57Z | `apply` | 8/8 — `store_admin` superutilisateur, `unified_store` non superutilisateur |
| 06:59Z | `probe` en production, en tant que `unified_store` sur TCP | 22/22 — lecture, écriture (annulée), séquences, verrou consultant OK ; 18 élévations refusées par le serveur (créer un rôle, changer le mot de passe de l'admin, `ALTER SYSTEM`, `COPY TO PROGRAM`, lire un fichier du serveur, lire `pg_authid`, créer ou renommer une base, prendre l'identité de l'admin, supprimer ou modifier une table…) ; `store_admin` s'authentifie avec son nouveau mot de passe |
| 06:59Z | sessions | 0 session restante sur `store_admin` (les 51 sessions antérieures s'étaient déjà recyclées), 41 sous `unified_store`, dernière écriture 15 s avant la mesure |
| 07:00Z → 07:20Z | journal du serveur | 0 `ERROR`, 0 `FATAL` |
| 07:04Z | balayage canonique `pg_lane_sweep.ps1` | vert, y compris les deux poignées de main PostgreSQL réelles |
| 07:15Z | commande exacte de la sauvegarde quotidienne, à taille réelle, en tant que `unified_store` | `pg_dump rc=0`, 979 Mo, 11 tables sur 11 |

La répétition a trouvé cinq défauts dans le script avant la production (état du rôle lu comme « unknown »
sous PG 18, requête de propriétaires mal formée, sonde exigeant le TLS là où il n'y en a pas, nom de rôle
temporaire refusé car réservé, fonction `gen_random_bytes` absente du cœur). Trois l'auraient arrêté au moment
de l'application. Aucun n'a atteint la production.

## Conséquences pour l'exploitation

| Opération | Compte à utiliser |
|---|---|
| Lecture, requêtes courantes, `pg_dump` quotidien | `unified_store` (inchangé) |
| Migration (`001_init_unified_store.sql` et suivantes), `createdb`, `dropdb`, `pg_restore`, création de rôle | `store_admin` : `docker exec -it postgres_production psql -U store_admin -d unified_store` (socket local, `trust`) |
| `store_admin` par TCP | mot de passe `STORE_ADMIN_PASSWORD` de `myia_postgres/.env` |

- **Reconstruction depuis un volume neuf** : l'entrypoint crée `unified_store` superutilisateur avec
  `POSTGRES_PASSWORD`. Dans ce cas, `POSTGRES_PASSWORD` est le mot de passe de la **flotte**. Rejouer l'étape 1
  (`apply`) juste après `initdb`, avant d'ouvrir le port.
- **Re-création du conteneur** (`docker compose up -d`) : `compose` lit tout `.env`, le conteneur portera donc
  aussi `STORE_ADMIN_PASSWORD` dans son environnement. Sans nouvelle exposition : qui peut lire l'environnement
  d'un conteneur peut déjà s'y connecter en `store_admin` par le socket local.
- `unified_store` ne peut plus faire `TRUNCATE` ni créer de table. Une ré-ingestion qui en aurait besoin passe
  par `store_admin`.

## Vérifier à tout moment

```bash
bash myia_postgres/scripts/security/apply-5072-step1-production.sh status   # rôles, droits, propriétaires, sessions
bash myia_postgres/scripts/security/apply-5072-step1-production.sh probe    # 22 vérifications, dont 18 élévations
```

Le balayage des 12 h porte la même garde (section « 2c. ROLES ») : `fleet_role_super=false` attendu.

## Retour arrière

```bash
bash myia_postgres/scripts/security/apply-5072-step1-production.sh rollback
```

Il retire les droits, arrête les sessions ouvertes sous `unified_store` (une requête en échec par session ;
elles vivent moins de 3 minutes), supprime ce rôle, renomme `store_admin` en `unified_store` et lui rend le mot
de passe de la flotte. Testé le 2026-12-11 sur la copie du schéma de production, avec une session ouverte.
Après un retour arrière, la ligne `STORE_ADMIN_PASSWORD` de `.env` n'est plus valable : la retirer.

## Scripts

| Fichier | Rôle |
|---|---|
| `scripts/security/apply-5072-step1.sh` | le changement, exécuté **dans** le conteneur : `check`, `apply`, `status`, `probe`, `rollback` |
| `scripts/security/apply-5072-step1-production.sh` | le lanceur depuis l'hôte : alimente le conteneur sur son entrée standard, ne montre jamais le mot de passe, l'écrit dans `.env` uniquement si `apply` réussit, refuse un `.env` que git n'ignore pas |
| `scripts/security/dryrun-option-c-5072.sh` | l'essai à blanc du 05/12 (conteneur jetable uniquement) |
