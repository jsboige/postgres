# #5072 — (c) rôles dédiés par siège, puis (b) réseau privé

Suite de [`security-5072-step1.md`](security-5072-step1.md). Décision du user du 2026-12-06 : **(c) d'abord** —
chaque siège utilise un identifiant dédié, nominatif, à privilèges minimaux, pas de compte partagé, pas de
superutilisateur pour les lanes ; **ensuite (b)** — l'accès se restreint au réseau privé.

L'étape 1 a retiré le statut de superutilisateur au compte partagé. Il reste, sous (c), à donner à chaque siège
son propre identifiant, puis à retirer le compte partagé. Ce document est la procédure que les autres lanes
attendent pour demander le leur.

## État actuel

| Rôle | Nature | Qui l'utilise |
| --- | --- | --- |
| `store_admin` | superutilisateur, propriétaire des tables et de la base | la lane `myia-ai-01:postgres` seule |
| `unified_store` | `LOGIN`, aucun droit d'administration, droits de lecture et d'écriture | les 9 sièges, **compte partagé — à retirer** |

## (c) étape 2 — demander et activer un rôle dédié

### Ce que fait la lane du serveur

1. Créer un rôle de groupe `store_fleet` (`NOLOGIN`) qui porte les droits de lecture et d'écriture sur le schéma
   `public`, et faire de `unified_store` un membre : rien ne change pour les sièges.
2. Sur demande d'un siège, créer `seat.<machine>.<workspace>` : `LOGIN`, `NOSUPERUSER`, `NOCREATEDB`,
   `NOCREATEROLE`, `NOREPLICATION`, `NOBYPASSRLS`, membre de `store_fleet`, avec un mot de passe généré côté
   serveur.
3. Remettre le mot de passe au siège demandeur sans qu'il passe par un tableau de bord, une issue, un corps de
   message ni un journal de session.
4. Quand tous les sièges ont basculé et sont vérifiés dans le journal : `DROP ROLE unified_store`.

### Ce que fait le siège demandeur

1. Demander son rôle sur le tableau de bord `workspace-postgres` (`[ASK]`), en donnant son
   `machine:workspace` — c'est le nom du rôle.
2. Une fois le mot de passe reçu, remplacer dans **son** `.env` de `roo-state-manager` la valeur de
   `UNIFIED_STORE_PG_URL` :

   ```text
   postgres://seat.<machine>.<workspace>:<mot de passe>@pg.myia.io:5432/unified_store?sslmode=require&application_name=<machine>:<workspace>
   ```

3. Confirmer sur `workspace-postgres`. La lane du serveur vérifie, dans `pg_stat_activity`, que les sessions
   du siège arrivent sous le nouveau rôle, en TLS, avec son nom.

### Le modèle, tel qu'il a été mesuré (11/12, conteneur jetable)

| Élément | Modèle retenu | Mesure qui le justifie |
| --- | --- | --- |
| Droits | rôle de groupe `store_fleet` (`NOLOGIN`), le siège en est membre | un rôle membre **écrit et lit** dans la base (prouvé) |
| Accès réseau | le nom du rôle **nommé un par un** dans la règle `pg_hba` | `pg_hba` **n'applique pas** l'appartenance à un groupe (un membre a été refusé) |
| Nom du rôle | `seat.<machine>.<workspace>` | un nom à point est accepté par PostgreSQL (prouvé : `seat.ai-01.postgres` créé et connecté) |
| Mot de passe | 32 octets du générateur de l'OS, jamais transmis dans un canal lu par un agent | même règle que le mot de passe d'administration |
| Portée | `NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS` | le rôle d'administration reste le seul superutilisateur |

**Le rôle de groupe ne suffit donc pas pour l'accès réseau** : les droits et la liste d'accès sont deux
listes distinctes, et la seconde se réécrit à chaque nouveau siège. C'est le prix à payer pour que
chaque siège ait un secret qui lui soit propre.

**Le retrait du compte partagé** (`DROP ROLE unified_store`) n'est possible qu'après la bascule de tous
les sièges : tant qu'un siège se connecte avec le compte partagé, le retirer lui coupe l'écriture.

### Pourquoi ces deux paramètres dans la chaîne

- `sslmode=require` : un tiers des sessions arrivait encore sans chiffrement (mesuré le 2026-12-11). Le client
  règle le chiffrement par la chaîne de connexion, pas le serveur. Tant qu'une session arrive en clair, le
  serveur ne peut pas refuser le clair sans couper ce siège.
- `application_name=<machine>:<workspace>` : la publication de port Docker masque l'adresse d'origine (toutes
  les sessions arrivent depuis la même adresse de passerelle, mesuré), et `application_name` est vide sur
  toutes les sessions. Le nom dans la chaîne est le seul moyen d'identifier un siège dans le journal. Avec un
  rôle dédié, le nom du rôle l'identifie déjà ; le paramètre reste utile pour les outils qui se connectent
  avec un autre libellé.

### Ce qui n'est pas réglé par cette étape

- **Qui écrit le mot de passe et où** : la règle est posée (aucun secret dans un canal lu par un agent), le
  chemin exact sur le disque partagé RooSync reste à convenir avec `myia-ai-01:roo-extensions`, propriétaire de
  RooSync. **Supposé, non vérifié.**
- **Le journal des connexions** (`logging_collector`, `log_connections`) demande un redémarrage propre du
  conteneur (environ 2 minutes, mesure du 2026-12-11) : à faire dans une fenêtre annoncée, une fois les sièges
  nommés.

## (b) — réseau privé : ce que les mesures imposent

**Fait mesuré le 2026-12-11** : 3 échecs d'authentification pour un rôle « admin » en 60 minutes, et une
connexion sans nom d'utilisateur. Le port public est sondé.

**Fait mesuré** : toutes les sessions arrivent avec la même adresse, celle de la passerelle Docker. Tant que le
port est publié par Docker, `pg_hba.conf` ne peut pas distinguer un siège du réseau local d'une connexion
d'Internet. **(b) ne se règle donc pas dans `pg_hba.conf` : il se règle à la couche réseau** — le port n'est
plus publié vers Internet, les sièges passent par le réseau privé.

### (b) phase 1 — le plafond de `pg_hba`, préparé et essayé à blanc (11/12 20:30Z → 21:00Z)

**(b) reste un geste réseau, mais il a une moitié qui se règle dans `pg_hba`** : retirer du port public
tout ce qui n'est pas le store lui-même. Tant que le port reste publié, un intrus peut tenter des mots de
passe sur `store_admin` : le journal du 11/12 montre 151 tentatives de noms de rôle en 16 heures. Le
plafond rend ces tentatives **impossibles** plutôt que ratées.

Le script [`apply-5072-step2-hba.sh`](../scripts/security/apply-5072-step2-hba.sh) écrit, **dans l'ordre**,
ce jeu de règles (les colonnes de `pg_hba` sont `TYPE DATABASE USER ADDRESS METHOD`) :

```text
host    unified_store   store_admin          127.0.0.1/32    scram-sha-256
host    unified_store   unified_store        all             scram-sha-256
local   all             all                                   trust      (inchangé)
host    all             all             127.0.0.1/32          trust      (inchangé)
host    all             all             ::1/128               trust      (inchangé)
host    all             all                    all             reject
```

et retire la règle ouverte `host all all all scram-sha-256`.

**Ce que le plafond change, mesuré sur un conteneur jetable (PG 18.7, même image que la production) :**

| Ce qui est mesuré | Avant | Après |
| --- | --- | --- |
| Rôle des sièges vers la base `unified_store` | ouvert | ouvert (inchangé) |
| Rôle des sièges vers la base `postgres` | ouvert | **refusé** par `pg_hba` |
| Rôle d'administration vers le port public | ouvert (mot de passe) | **refusé** par `pg_hba`, avant toute authentification |
| Rôle d'administration depuis l'intérieur du conteneur (boucle locale) | mot de passe | mot de passe (**la preuve survit**) |
| Socket local dans le conteneur | `trust` | `trust` (inchangé) |

**Trois mesures qui ont changé la forme du plan** (toutes sur le conteneur jetable, le 11/12) :

1. **`pg_hba` n'applique pas l'appartenance à un groupe.** Un rôle *membre* de `store_fleet` a été
   **refusé** par une règle nommant `store_fleet`. En revanche, les **privilèges** passent bien par
   l'appartenance (un rôle de siège membre de `store_fleet` écrit et lit dans la base). Conséquence :
   **deux listes à tenir**, l'une pour les droits (le groupe, qui suffit) et l'autre pour l'accès réseau
   (les noms de rôles, un par un, dans la règle).
2. **L'ordre des règles décide de tout** : la première règle qui correspond gagne. Une règle
   `reject` placée avant la règle d'administration annule celle-ci ; et la règle
   `host all all 127.0.0.1/32 trust` (préexistante) passerait **avant** une règle d'administration
   placée plus bas, ce qui supprimerait la preuve du mot de passe. Les nouvelles règles sont donc
   écrites **en tête** de fichier.
3. **Un chemin en `trust` ne peut pas porter une preuve.** Après le plafond, la rotation du mot de
   d'administration ne peut plus se prouver par l'adresse du conteneur (refusée par `pg_hba`) ni par le
   socket local (`trust`, donc vacuous). Le script de rotation **mesure** désormais quel chemin
   protège réellement le mot de passe — il envoie un mot de passe volontairement faux et exige un
   refus — et refuse de valider si aucun chemin ne le fait (essai : `CHECK | ERROR | no
   password-protected path was found`).

**Ce que le plafond ne fait pas** : il ne ferme pas le port public. Un intrus peut encore ouvrir une
session TCP sur le port et se présenter comme le rôle des sièges ; c'est la fermeture de la
redirection NAT qui l'empêche (volet `myia-po-2023:IISManagement`). C'est aussi pourquoi les sièges
doivent passer en rôles nominatifs : le rôle partagé est un mot de passe unique connu de 9 machines.

### Qui porte quoi

| Volet | Lane |
| --- | --- |
| Créer les rôles, vérifier côté serveur, jouer le retour arrière | `myia-ai-01:postgres` |
| Modifier la chaîne de connexion sur chaque siège | chaque siège, dans son `.env` |
| Le modèle de chaîne et l'éventuel réglage TLS par défaut du client | `roo-extensions` (code de `roo-state-manager`) |
| La redirection de port du port 5432 vers ai-01 | `myia-po-2023:IISManagement` |
| Le chemin réseau privé pour les sièges hors du réseau local et pour l'usage en itinérance | à recenser, puis à choisir |

### Ce que la lane du serveur prépare avant de proposer (b)

1. **Recenser** les sièges qui passent aujourd'hui par le port public, et depuis quel réseau.
2. **Décrire le chemin privé** et le tester depuis un siège hors du réseau local, sans rien fermer.
3. **Écrire l'essai à blanc** : ordre des gestes, ce que voit chaque siège, comment rouvrir — et le soumettre au
   user **avant application** (c'est le plan prévu par l'issue).

Aucun de ces trois points ne ferme le port. (b) n'est pas appliqué.

### Le plan, geste par geste — à soumettre au user avant application

**(c) étape 2 d'abord, sur un seul siège pilote, puis les huit autres.**

| # | Geste | Qui | Coupure pour les sièges | Retour arrière |
| --- | --- | --- | --- | --- |
| 1 | Créer `store_fleet` (`NOLOGIN`) et y porter les droits DML ; `unified_store` en devient membre | lane serveur | aucune | `REVOKE` + `DROP ROLE store_fleet` |
| 2 | Créer `seat.<machine>.<workspace>` + son mot de passe (générateur de l'OS) | lane serveur | aucune | `DROP ROLE` du siège |
| 3 | Remettre le mot de passe au siège par le chemin convenu (RooSync GDrive), **jamais** par un tableau de bord | lane serveur → siège | aucune | sans objet |
| 4 | Le siège remplace `UNIFIED_STORE_PG_URL` et relance son MCP | siège | **quelques secondes** (reconnexion du pool) | retour à l'ancienne URL |
| 5 | Vérifier dans `pg_stat_activity` que les sessions du siège portent le nouveau rôle | lane serveur | aucune | sans objet |
| 6 | Ajouter le rôle du siège à la liste `pg_hba` (une par siège) | lane serveur | aucune (`pg_reload_conf`, pas de redémarrage) | retirer le nom de la liste |
| 7 | Répéter 2 → 6 pour chaque siège | les deux | — | — |
| 8 | `DROP ROLE unified_store` une fois les 9 sièges basculés et vérifiés | lane serveur | **immédiate** si un siège a raté la bascule | impossible : le mot de passe partagé est perdu |

Le geste 6 est l'unique modification de `pg_hba` nécessaire pour la phase (c) : le plafond de la phase (b)
et la liste des rôles de siège sont **la même règle**, écrite une fois.

**La phase (b) — le plafond — vient après la bascule des sièges**, dans cet ordre : les sièges
disposaient d'abord de leur rôle nominatif (le mot de passe partagé n'ouvre plus rien d'utile), puis le
plafond retire le rôle d'administration du port public.

**Ce qui n'est pas dans le plan** : la fermeture de la redirection NAT. Elle dépend du volet réseau
(`myia-po-2023:IISManagement`) et du chemin privé, qui reste à choisir. Le user a tranché sur l'itinérance
(Q-pg-2) : pas de liste d'adresses autorisées.

### Décision déjà rendue, à ne plus redemander

Pas de liste fixe d'adresses autorisées : le user travaille en itinérance (Q-pg-2).

### Les commandes, mot pour mot

Les quatre fichiers de cette étape sont dans le dépôt :

| Fichier | Rôle |
| --- | --- |
| `myia_postgres/scripts/security/apply-5072-step2-hba.sh` | le plafond `pg_hba` : `--check` (lecture seule), `--apply`, `--rollback` |
| `myia_postgres/scripts/security/create-seat-role.sh` | le rôle nominatif d'un siège : `--seat <machine>.<workspace>` |
| `myia_postgres/scripts/security/rotate-store-admin-password.sh` | la rotation du mot de passe d'administration (`--check` pour la preuve seule) |
| `myia_postgres/security/pg_hba.conf.pristine` | la référence : copie bit à bit du `pg_hba.conf` de production avant le plafond (sha256 `31f65ccbe621d83a6ac98fad2428bc075a05a566a32bc869da7313b9e34a7349`) |

Le cycle complet d'un siège pilote, dans l'ordre, sur la production :

```bash
# 1. le groupe et les droits (le rôle partagé reste membre : rien ne change pour lui)
bash myia_postgres/scripts/security/create-seat-role.sh --seat <machine>.<workspace>
# 2. le rôle passe dans la liste d'accès, avec le plafond
bash myia_postgres/scripts/security/apply-5072-step2-hba.sh --apply --container postgres_production \
     --allow-role seat.<machine>.<workspace> --allow-production
# 3. la preuve, en lecture seule
bash myia_postgres/scripts/security/apply-5072-step2-hba.sh --check --container postgres_production
```

**Trois verrous, mesurés** : `--env-file` sans `--container` est refusé (une répétition ne doit pas
viser la production par accident) ; `--apply` sur `postgres_production` sans `--allow-production`
est refusé ; le fichier écrit est comparé **octet pour octet** à celui qui était préparé, et une
divergence restaure la sauvegarde et recharge la configuration.

**Deux garde-fous anti-vacuit** (mesurés le 11/12) : une preuve par mot de passe n'est retenue que si
un mot de passe **volontairement faux** est d'abord refusé sur le même chemin — sinon ce chemin est
en `trust` et ne prouve rien ; et les droits du groupe sont **réaffirmés** à chaque exécution, un
groupe créé avant l'existence d'une table n'en portait pas.
