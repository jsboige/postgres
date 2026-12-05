# Option (c) de #5072 — accès sécurisé : essai à blanc mesuré

**Date :** 2026-12-05 ~19:27Z · **Auteur :** lane `myia-ai-01:postgres` · **Statut : essai seul, AUCUN geste en production.**
**Issue :** `jsboige/roo-extensions#5072` · **Script :** `myia_postgres/scripts/security/dryrun-option-c-5072.sh`

## But

Mesurer, sur la **version exacte de production (PostgreSQL 18.7)**, ce que l'option (c) de #5072 exige réellement : rôle de flotte sans superutilisateur, chiffrement obligatoire, journal des connexions borné. Trois surprises attendues : ce qui casse, ce qui n'est pas réversible, et le coût sur les 9 sièges.

**Environnement :** conteneur jetable `pg_dryrun_5072` (image `postgres:18-trixie` locale, déjà utilisée en production), 512 Mo, 1 CPU, **aucun port publié**, aucun accès aux données réelles, supprimé à la fin. Script protégé par un garde-fou : refuse de tourner sans `DRYRUN_CONFIRM=1`.

**Résultat : 43 contrôles, 43 conformes** (phase A 33, phase B 10 après redémarrage).

## Faits mesurés (18.7, 05/12 19:2xZ)

1. **Le superutilisateur créé par `initdb` ne peut PAS perdre SUPERUSER.** `ALTER ROLE unified_store NOSUPERUSER` →
   `ERROR: permission denied to alter role / DETAIL: The bootstrap superuser must have the SUPERUSER attribute`,
   **par lui-même comme par un autre superutilisateur**. « Rétrograder le compte existant » est donc impossible.
2. **Ce même rôle peut être RENOMMÉ par un autre superutilisateur** (accepté). Une session ne peut pas renommer
   son propre utilisateur (`session user cannot be renamed`) : le renommage exige une session tierce.
3. **Design retenu, validé de bout en bout** : renommer l'oid 10 `unified_store` → `store_admin` (compte
   d'administration), créer un **nouveau rôle `unified_store`** `LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE`,
   lui transférer la propriété des tables, `GRANT CREATE ON SCHEMA public` (pour les migrations futures).
   → **Aucune URL ni identifiant à changer sur les 9 sièges.** Le [INFO] du 04/12 qui annonçait un changement
   d'URL par siège est **évitable**.
4. **Le rôle de flotte non superutilisateur suffit à tout le travail normal** : rejoue `001_init_unified_store.sql`
   (CREATE TABLE/INDEX, COMMENT), fait INSERT/UPDATE/DELETE/TRUNCATE, CREATE/DROP TABLE, et **`pg_dump`**
   (la sauvegarde quotidienne continue de fonctionner : dump de 9 281 o sur le jeu d'essai).
5. **18 tentatives d'élévation, toutes refusées par le serveur** : CREATE ROLE superuser · changer le mot de passe
   de l'admin · ALTER/renommer l'admin · ALTER SYSTEM · COPY TO PROGRAM · COPY FROM fichier serveur · `pg_read_file`
   · **`pg_authid` (empreintes des mots de passe)** · DROP/RENAME DATABASE · CREATE EXTENSION · SET SESSION
   AUTHORIZATION · `pg_backup_start` · CREATE DATABASE · terminer une session de l'admin.
6. **`hostssl` s'applique par simple `reload`, sans redémarrage** : la règle `host all all all scram-sha-256`
   remplacée par `hostssl all all all scram-sha-256` → sans TLS, `FATAL: no pg_hba.conf entry … no encryption` ;
   avec TLS, OK ; mot de passe faux, refus ; **l'admin aussi**.
   ⚠ **Conséquence opérationnelle** : les sessions sans TLS mesurées aujourd'hui (6 sur 91 le 05/12 à 19:00Z,
   19 sur 74 le 04/12) seraient **refusées**. Il faut d'abord poser `sslmode=require` (ou `PGSSLMODE=require`)
   dans les URL des sièges, constater **0 session sans TLS** dans `pg_stat_ssl`, **puis** basculer la règle.
7. **Journal des connexions nominatif et borné** : `log_connections`/`log_disconnections` + `log_line_prefix`
   avec `%a` produisent des lignes comme
   `… unified_store@unified_store app=myia-web1 LOG: connection authorized: … SSL enabled (protocol=TLSv1.3…)`
   et tracent les refus (`no pg_hba.conf entry`). Borné par `logging_collector=on`, `log_filename='postgresql-%a.log'`,
   `log_truncate_on_rotation=on` → 7 fichiers au plus, 50 Mo/jour au plus, dans le volume.
   ⚠ **`logging_collector` exige un REDÉMARRAGE** (paramètre postmaster) : arrêt propre ≈ 1 s (mesuré le 03/12).
   Le [INFO] du 04/12 disait « aucun arrêt » — **faux pour cette partie**.
8. **Sessions en vol au basculement** : une session ouverte **avant** le renommage reste une session
   **d'administration** (elle suit l'oid 10) jusqu'à sa fermeture. Mesuré : 1 session, terminée par l'admin,
   le client voit la coupure. En production ≈ 56 connexions à couper d'un geste ; les pools se reconnectent
   (blip comparable au redémarrage mensuel déjà subi).
9. **Retour arrière rejoué, état initial retrouvé à l'identique** : REASSIGN → DROP ROLE (flotte) → renommage
   inverse → superutilisateur temporaire supprimé → un seul rôle `unified_store`, mêmes attributs, propriétaire
   des 2 bases, règle 7 de nouveau `host`, TLS sans certificat de nouveau accepté.
10. **Chaîne sauvegarde → restauration validée dans le nouveau design** : dump par la **flotte**, `pg_restore`
    par l'**administrateur** (la flotte n'a pas CREATEDB — refusé), contenu restitué et propriétaires corrects.
    ⚠ **`REASSIGN OWNED` déplace aussi la propriété des BASES** (mesuré) : pour garder les bases à l'admin,
    transférer la propriété **table par table** (`ALTER TABLE … OWNER TO` — séquences et index suivent).

## Séquence de basculement proposée (production, si le user choisit (c))

1. Décision user : (c) + oui/non pour le compte d'administration. Le mot de passe de **flotte** reste celui
   d'aujourd'hui ⇒ aucune action sur les 9 sièges pour cette étape.
2. Backup du jour déjà fait (02:33) ; fenêtre annoncée sur `global` + `machine` (blip ~1–2 s).
3. Une session unique (`docker exec`), dans cet ordre : superutilisateur temporaire `pg_mover` →
   `ALTER ROLE unified_store RENAME TO store_admin` → `CREATE ROLE unified_store LOGIN PASSWORD '<mot de passe
   de flotte actuel>' NOSUPERUSER NOCREATEDB NOCREATEROLE` → `ALTER TABLE … OWNER TO unified_store` pour les
   11 tables (index et séquences suivent) → `GRANT CREATE ON SCHEMA public TO unified_store` →
   `ALTER ROLE store_admin PASSWORD '<nouveau, jamais dans git>'` → couper les sessions restées sur `store_admin`
   → `DROP ROLE pg_mover`.
4. Passage de `sslmode=require` sur les 9 sièges (lanes propriétaires) → vérifier **0** session sans TLS dans
   `pg_stat_ssl` (sur plusieurs heures, couvrant les pics) → puis `hostssl` + `reload`.
5. Journal des connexions : `ALTER SYSTEM SET logging_collector=on` + paramètres associés, puis **un** redémarrage
   propre (≈ 1 s).
6. Vérifications : `pg_stat_activity.usename`, aucune session `store_admin` hors administration, dump du lendemain
   sur 2/2 jambes, handshake §6 sur les deux endpoints.
7. Rollback (mesuré) : renommage inverse + `DROP ROLE` de la flotte + `ALTER SYSTEM RESET` + `pg_hba` d'origine.
   Le mot de passe de flotte restant inchangé, les sièges retombent sur l'admin : **le rollback ne coupe personne**.

## Limites de l'essai

- Conteneur neuf, 2 tables, ~2 comptes : ni les 56 connexions, ni les 11 tables réelles, ni les 7,9 M messages ;
  le blip de reconnexion n'est **pas** représentatif — il se mesurera au geste.
- **`ssl=off` par défaut dans un conteneur neuf** : la production tient son `ssl=on` de son volume
  (source `configuration file`), **pas du compose**. Un volume vierge recréé depuis ce compose n'aurait pas TLS.
  (Constat hors périmètre de #5072, à traiter à part si on veut la reproductibilité.)
- `pg_hba.conf` et `postgresql.conf` vivent dans le volume : les modifications survivent à un `--force-recreate`,
  pas à la perte du volume. Un `pg_hba.conf` versionné monté en lecture seule serait plus sûr (à décider).

## Ce qui reste au user

Un choix **a / b / c** (et, si (c), oui/non pour la création du compte d'administration).
**Aucun geste n'a été appliqué en production.**
