# #5072 — (c) rôles dédiés par siège, puis (b) réseau privé

Suite de [`security-5072-step1.md`](security-5072-step1.md). **Ordre acté le 15/12** (réponse du mainteneur, relevé c0357) :
**(c) puis (a) puis (b)**, avec propale de transition : [`security-5072-proposal-transition.md`](security-5072-proposal-transition.md).
Décision du user du 2026-12-06 : **(c) d'abord** —
chaque siège utilise un identifiant dédié, nominatif, à privilèges minimaux, pas de compte partagé, pas de
superutilisateur pour les lanes ; **ensuite (b)** — l'accès se restreint au réseau privé.

L'étape 1 a retiré le statut de superutilisateur au compte partagé (appliquée le 2026-12-11). Il reste, sous
(c), à donner à chaque siège son propre identifiant, puis à retirer le compte partagé de la liste d'accès.
Ce document est la procédure que les autres lanes attendent pour demander le leur.

**Rien de l'étape 2 n'est appliqué en production.** Le choix de l'ordre d'ouverture est posé au user
(`Q-PG-4`, registre `global`) : (a) un siège pilote d'abord, puis le plafond ; (b) le plafond d'abord ;
(c) attendre.

## État actuel

Mesuré sur la production le 2026-12-11 à 23:11Z, en lecture seule :

| Élément | État |
| --- | --- |
| Rôles | 2 : `store_admin` (superutilisateur), `unified_store` (connexion seule, droits de lecture et d'écriture) |
| `store_fleet`, `seat.*` | absents |
| `pg_hba.conf` | 7 règles, 0 erreur, identique bit à bit à la référence (sha256 `31f65ccb…7349`) ; dernière règle ouverte : `host all all all scram-sha-256` |
| Sauvegardes de `pg_hba.conf` dans le conteneur | 0 |
| Sonde de l'étape 1 | 15/15, 17 812 conversations |

## (c) étape 2 — demander et activer un rôle dédié

### Ce que fait la lane du serveur

1. Créer le rôle de groupe `store_fleet` (`NOLOGIN`) qui porte les droits de lecture et d'écriture sur le
   schéma `public`, et faire de `unified_store` un membre : rien ne change pour les sièges. Les droits sont
   **réaffirmés à chaque exécution** (un groupe créé avant une table n'en portait pas : mesuré).
2. Créer `seat.<machine>.<workspace>` : `LOGIN`, `NOSUPERUSER`, `NOCREATEDB`, `NOCREATEROLE`,
   `NOREPLICATION`, `NOBYPASSRLS`, membre de `store_fleet`, avec un mot de passe de 32 octets du générateur
   de l'OS. **Quand le plafond est en place, le rôle est créé en même temps que sa place sur la liste
   d'accès** : sous le plafond, un rôle qui n'y est pas est refusé avant l'authentification.
3. **Prouver** le rôle : ses attributs, son appartenance au groupe, une session par TCP avec son mot de
   passe, la lecture d'une vraie table, le refus d'un ordre d'administration. Si une preuve échoue,
   l'exécution **s'annule elle-même** : le rôle sort de la liste d'accès, puis est supprimé.
4. Remettre le mot de passe au siège demandeur par **un fichier neuf** (`--store-in`), jamais par un tableau
   de bord, une issue, un corps de message, un journal — **ni la sortie standard** (voir « Mot de passe »).
5. Quand les neuf sièges ont basculé et sont vérifiés dans `pg_stat_activity` : retirer `unified_store` de
   la liste d'accès (geste 8). Le rôle reste : la sauvegarde quotidienne l'utilise, par le socket local.

### Ce que fait le siège demandeur

1. Demander son rôle sur le tableau de bord `workspace-postgres` (`[ASK]`), en donnant son
   `machine` et **le chemin de son workspace tel que le siège le connaît** (par exemple
   `d:/Dev/CoursIA-2`) : c'est de là que le nom du rôle est dérivé, et le résultat lui est rendu.
2. Une fois le fichier de crédentials reçu (`PGUSER`, `PGPASSWORD`), remplacer dans **son** `.env` de
   `roo-state-manager` la valeur de `UNIFIED_STORE_PG_URL` :

   ```text
   postgres://seat.<machine>.<workspace>:<mot de passe>@pg.myia.io:5432/unified_store?sslmode=require&application_name=<machine>:<workspace>
   ```

3. Confirmer sur `workspace-postgres`. La lane du serveur vérifie, dans `pg_stat_activity`, que les sessions
   du siège arrivent sous le nouveau rôle, en TLS, avec son nom.

### Le modèle, tel qu'il a été mesuré (11/12, conteneurs jetables PG 18.7, même image que la production)

| Élément | Modèle retenu | Mesure qui le justifie |
| --- | --- | --- |
| Droits | rôle de groupe `store_fleet` (`NOLOGIN`), le siège en est membre | un rôle membre **écrit et lit** dans la base (prouvé) ; le groupe doit avoir la forme attendue (`super=false login=false`), sinon le script refuse |
| Accès réseau | chaque rôle **nommé un par un** dans la règle `pg_hba` | `pg_hba` **n'applique pas** l'appartenance à un groupe (un membre a été refusé) |
| Nom du rôle | `seat.<machine>.<workspace>`, dérivé du chemin du workspace | `myia-po-2023:d:/Dev/CoursIA-2` donne `seat.myia-po-2023.d-dev-coursia-2` |
| Mot de passe | 32 octets de `/dev/urandom`, écrit dans un fichier neuf, jamais affiché | les commandes d'une session agent de cet hôte étaient des lignes du store 13 minutes après avoir été tapées (mesuré le 11/12 : `seat.fault.c`, tapé à 22:27Z, trouvé à 22:40Z, lisible par `unified_store`) |
| Portée | `NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS` | le rôle d'administration reste le seul superutilisateur |
| Aucun objet | un rôle de siège ne possède rien, n'a pas `CREATE` | son retrait est donc sans perte ; un mot de passe perdu se remplace par un retrait puis une création |

**Le rôle de groupe ne suffit donc pas pour l'accès réseau** : les droits et la liste d'accès sont deux
listes distinctes, et la seconde se réécrit à chaque siège. C'est le prix à payer pour que chaque siège ait
un secret qui lui soit propre.

### Pourquoi ces deux paramètres dans la chaîne

- `sslmode=require` : un tiers des sessions arrivait encore sans chiffrement (mesuré le 2026-12-11). Le client
  règle le chiffrement par la chaîne de connexion, pas le serveur. Tant qu'une session arrive en clair, le
  serveur ne peut pas refuser le clair sans couper ce siège.
- `application_name=<machine>:<workspace>` : la publication de port Docker masque l'adresse d'origine (toutes
  les sessions arrivent depuis la même adresse de passerelle, mesuré), et `application_name` est vide sur
  toutes les sessions. Avec un rôle dédié, le nom du rôle identifie déjà le siège ; le paramètre reste utile
  pour les outils qui se connectent avec un autre libellé.

## Le plafond — (b) phase 1, préparé et joué à blanc (11/12, 20:30Z → 23:15Z)

**Fait mesuré le 2026-12-11** : 3 échecs d'authentification pour un rôle « admin » en 60 minutes, et une
connexion sans nom d'utilisateur. Le port public est sondé : le journal du 11/12 montre 151 tentatives de
noms de rôle en 16 heures.

**(b) reste un geste réseau, mais il a une moitié qui se règle dans `pg_hba`** : retirer du port public tout
ce qui n'est pas le store lui-même. Le plafond rend ces tentatives **impossibles** plutôt que ratées.

Le script [`apply-5072-step2-hba.sh`](../scripts/security/apply-5072-step2-hba.sh) écrit, **en tête de
fichier** (la première règle qui correspond gagne), ce jeu de règles :

```text
host    unified_store   store_admin          127.0.0.1/32    scram-sha-256   (preuve du mot de passe d'administration, de l'intérieur seulement)
host    unified_store   <liste d'accès>      all             scram-sha-256   (les rôles autorisés sur le port public, séparés par des virgules)
local   all             all                                   trust           (inchangé)
host    all             all             127.0.0.1/32          trust           (inchangé)
host    all             all             ::1/128               trust           (inchangé)
host    all             all                    all             reject          (tout le reste est refusé, avant l'authentification)
```

et retire la règle ouverte `host all all all scram-sha-256`. La liste d'accès contient d'abord
`unified_store` ; chaque siège basculé s'y ajoute ; le geste 8 en retire `unified_store`.

**Ce que le plafond change, mesuré sur un conteneur jetable :**

| Ce qui est mesuré | Avant | Après |
| --- | --- | --- |
| Rôle des sièges vers la base `unified_store` | ouvert | ouvert (inchangé) |
| Rôle des sièges vers la base `postgres` | ouvert | **refusé** par `pg_hba` |
| Rôle d'administration vers le port public | ouvert (mot de passe) | **refusé** par `pg_hba`, avant toute authentification |
| Rôle d'administration depuis l'intérieur du conteneur (boucle locale) | `trust` (ne prouvait rien) | mot de passe (**la preuve devient réelle**) |
| Socket local dans le conteneur | `trust` | `trust` (inchangé) |

**Quatre mesures qui ont changé la forme du plan** :

1. **`pg_hba` n'applique pas l'appartenance à un groupe.** Un rôle *membre* de `store_fleet` a été
   **refusé** par une règle nommant `store_fleet`. En revanche, les **privilèges** passent bien par
   l'appartenance. Conséquence : **deux listes à tenir**, l'une pour les droits (le groupe, qui suffit) et
   l'autre pour l'accès réseau (les noms de rôles, un par un, dans la règle).
2. **L'ordre des règles décide de tout.** La règle `host all all 127.0.0.1/32 trust` (préexistante)
   passerait **avant** une règle d'administration placée plus bas, ce qui supprimerait la preuve du mot de
   passe. Les nouvelles règles sont donc écrites **en tête** de fichier.
3. **Un chemin en `trust` ne peut pas porter une preuve.** Chaque preuve par mot de passe choisit son
   chemin **par mesure** : un mot de passe volontairement faux doit d'abord être refusé sur ce chemin. Sous
   le plafond, l'adresse du conteneur est refusée à l'administration et la rotation se prouve sur la boucle
   locale (mesuré : `PATH | own-ip gave no verdict`, puis `PATH | loopback is password-protected`).
4. **La publication de port Docker masque l'adresse d'origine.** Toutes les sessions arrivent avec l'adresse
   de la passerelle : `pg_hba.conf` ne peut pas distinguer un siège du réseau local d'une connexion
   d'Internet. **(b) ne se règle donc pas dans `pg_hba.conf` : il se règle à la couche réseau.**

### Les modes du script de plafond

| Mode | Effet | Retour |
| --- | --- | --- |
| `--check` | lecture seule : règles en vigueur, liste d'accès, liste qu'un `--apply` écrirait, sauvegardes, conséquences mesurées | 0 ; **1 quand un `--apply` avec cette liste serait refusé** |
| `--apply` | première fois : installe le plafond avec la liste. Ensuite : **met la liste à jour** (`--allow-role` ajoute, `--drop-role` retire), prend une nouvelle sauvegarde, recharge (aucun redémarrage), prouve | 0 ; 4 = une preuve a échoué **et** le fichier précédent est remis ; 5 = la remise en place a échoué |
| `--rollback` | annule **le dernier `--apply`** : restaure la sauvegarde la plus récente | 0 ; « NOTHING TO UNDO » si le fichier lui est déjà égal ; refusé si le plafond n'est pas installé |
| `--rollback-all` | retire le plafond : restaure la plus ancienne sauvegarde (le fichier d'origine) | 0 ; refusé si le plafond n'est pas installé |

`--rollback` ne recule jamais de plus d'un changement. Une entrée devenue inerte (un rôle de siège supprimé
à la main) fait refuser `--apply` (et rend 1 à `--check`) **mais n'empêche ni `--rollback` ni
`--rollback-all`** : la sortie de secours reste libre (mesuré).

### Ce que le script compare avant et après

Un changement de la liste n'est écrit que s'il y a **quelque chose à comparer** :

- un rôle de la liste dont le mot de passe est connu du script (le compte partagé, ou `--probe-role`) doit
  **ouvrir** le store **avant** le changement ; après, il doit l'ouvrir toujours, et être refusé sur la base
  `postgres` ;
- un rôle qui **sort** de la liste doit être **refusé** après (mesuré pour le compte partagé au geste 8) ;
- quand aucun rôle de la liste n'a de mot de passe connu (après le geste 8, les sièges gardent le leur), la
  comparaison est portée par un rôle connu que la liste **refuse** : le siège en cours de création, ou le
  compte partagé. « Le port public répond » est alors prouvé par le refus lui-même, et ce refus doit se
  retrouver après une remise en place.

Sans cette dernière règle, **aucun siège n'aurait pu être ajouté, et aucun rôle retiré, une fois le compte
partagé sorti de la liste** (trouvé par lecture, puis joué : ajout, retrait et annulation après le geste 8).

### Verrous, mesurés

- `--apply`, `--rollback`, `--rollback-all` sur `postgres_production` exigent `--allow-production` : refusé sinon.
- Le mot de passe d'administration de production n'entre que dans le conteneur de production. Sur un autre
  conteneur, la preuve de la boucle locale est **ignorée**, sauf si une répétition nomme son propre fichier
  (`--env-file`) ou sa propre valeur. Sur production, cette preuve n'est jamais ignorée : un mot de passe
  d'administration absent est une preuve **échouée**.
- Un rôle de la liste doit exister, savoir se connecter et ne pas être superutilisateur ; `store_admin` ne
  peut pas y figurer ; la liste ne peut pas rester vide.
- Une règle qui resterait ouverte arrête le script **avant** toute écriture (mesuré : `host all all
  10.0.0.0/8 scram-sha-256` ajouté à la main).
- Le fichier écrit est comparé **octet pour octet** à celui qui était préparé ; le rechargement est attendu
  (le temps de chargement change) avant toute preuve ; une remise en place est vérifiée identique à la
  sauvegarde, en train d'être chargée, et analysée sans erreur.
- La sauvegarde n'est jamais écrasée (deux changements à la même seconde).

### Ce que le plafond ne fait pas

Il ne ferme pas le port public. Un intrus peut encore ouvrir une session TCP sur le port et se présenter
comme un rôle de la liste ; c'est la fermeture de la redirection NAT qui l'empêche (volet
`myia-po-2023:IISManagement`). Tant que le compte partagé est sur la liste, son mot de passe unique reste
connu de 9 machines : c'est la raison d'aller jusqu'au geste 8.

## L'incident du 11/12 (21:08Z) — et ce qui en découle

**Ce qui s'est passé.** À 21:08:41Z, la lane a lancé `create-seat-role.sh --seat probe.readonly` sur
`postgres_production` en le croyant une sonde en lecture seule. Le script de l'époque **écrivait** par défaut :
il y a créé `store_fleet` et `seat.probe.readonly` (avec un mot de passe), accordé les droits, modifié les
privilèges par défaut, et écrit une clé `SEAT_PASSWORD_…` dans `myia_postgres/.env`. **Sans le feu vert du
user.**

**Le retour arrière** (21:12Z → 21:20Z), en une transaction : rôle de siège supprimé, droits, privilèges par
défaut et appartenance retirés, groupe supprimé ; clé ôtée du `.env` par renommage.

**Vérifié identique à l'étape 1** : 2 rôles, `unified_store` membre de rien, 11 tables et 3 séquences avec
leurs droits d'avant, `pg_hba.conf` inchangé, `.env` à nouveau 2 clés, mot de passe d'administration accepté.
Le journal du serveur ne nomme le rôle que sur deux lignes, toutes deux des sondes à faux mot de passe de la
lane ; `log_connections` est désactivé, donc une connexion réussie n'y laisserait pas de trace.

**Ce qui en découle** (mesuré sur la production, refus avant le premier ordre) :

- `create-seat-role.sh` a un mode `--check` en lecture seule, et **exige `--allow-production`** pour créer,
  retirer un siège ou retirer le groupe sur `postgres_production` ;
- la destination du mot de passe est **imposée avant** que le rôle existe, et `myia_postgres/.env` est
  refusé pour elle : ce fichier est lu par `docker compose`, et **chaque clé qu'il contient entre dans
  l'environnement du conteneur** à sa prochaine recréation ;
- il n'y a **pas de mode « afficher le mot de passe »** : la sortie d'une session agent de cet hôte est
  ingérée par le store (mesuré, voir « Le modèle »).

## Revues

**Deuxième revue indépendante (11/12)** : les 7 constats de la première sont clos ; 10 nouveaux sur les
scripts de l'étape 1, tous corrigés et rejoués — préconditions de stockage **avant** le changement, racine
du dépôt résolue depuis l'emplacement du script, décision de stocker prise sur la présence de la ligne (pas
sur le code de retour), réglages de journalisation posés localement dans les deux transactions, refus d'un
mot de passe de flotte vide au retour arrière, statut de la suppression du superutilisateur temporaire testé
(plus la sonde « un seul superutilisateur »), tolérance au retour chariot, verrou advisory sans attente,
mot de passe d'administration de production transmis au conteneur de production seulement, décisions prises
sur le seul code de retour, comparaison par égalité.

**Relecture des scripts de l'étape 2 (11/12, 22:00Z → 23:15Z), avant tout usage en production.** Défauts
trouvés par lecture et en répétition, corrigés : la première version du plafond **refusait toute mise à jour**
une fois le marqueur posé (un siège n'aurait jamais pu entrer sur la liste) ; son retour arrière lisait le
statut de `sed` et non celui de la copie ; ses preuves pouvaient courir avant le rechargement ; une règle
ouverte d'une autre forme serait restée ouverte ; après le geste 8, plus aucune mise à jour n'était possible ;
le mot de passe d'administration de production pouvait être transmis à un autre conteneur ; `--print-password`
existait ; un retrait qui ne trouve rien répondait « REMOVED » avec un code de succès ; le retour arrière de
l'étape 1 n'était pas gardé contre des sièges encore en place ; une entrée inerte bloquait `--rollback-all`.

Chaque correction a été rejouée sur un conteneur jetable (PG 18.7, 15 001 conversations synthétiques) :
création avant le plafond, sous le plafond, et après le geste 8 ; retrait d'un siège et du groupe ; les quatre
retours arrière ; pannes injectées (preuve qui échoue après l'inscription, rôle qui ne peut pas être prouvé,
port erroné) : dans chaque cas, **aucun rôle ne reste** derrière l'exécution qui a échoué.

**Troisième revue indépendante (12/12)** : 3 constats importants et 14 détails, tous vérifiés par mesure
avant d'être corrigés, puis rejoués sur un conteneur jetable (`pg-reh5`, PG 18.7, port 55437).

Les constats importants :

1. **Le geste 8 cassait la surveillance.** Une fois le compte partagé hors de la liste d'accès, le serveur le
   refuse *avant* le mot de passe : c'est une réponse du serveur, pas un port mort. La sonde de la section 6
   du balayage la lisait « PG FAIL », et le skill prescrivait alors un **redémarrage de la production à chaque
   cycle**. Corrigé : la sonde vit maintenant dans son propre script (`pg_handshake_probe.ps1`), qui lit la
   règle d'accès en vigueur et distingue les trois cas — `PG OK`, `PG OK (access list)` (l'état attendu après
   le geste 8) et `PG FAIL` (dont le cas alarmant : un refus alors que le compte partagé est *encore* sur la
   liste, ce qui signifie que les sièges sont coupés).
2. **La sémantique de `--rollback`.** Le script choisissait la sauvegarde la plus récente, sans vérifier qu'elle
   était restaurable : une sauvegarde tronquée, vide, ou égale au fichier en force, pouvait être restaurée à la
   place. Corrigé : chaque sauvegarde est examinée avant d'être retenue (non vide, lisible, différente du
   fichier en force, une liste d'accès dont les rôles existent encore et ne sont pas superutilisateurs, aucune
   règle ouverte), et chaque refus est dit avec sa raison. La sauvegarde **d'avant le plafond** est aussi
   restaurable : c'est le fichier que le conteneur avait — et la ligne qui le dit annonce que le plafond est
   retiré et que la surface TCP redevient ouverte.
3. **La remise du mot de passe par `stdin`.** Une seule tentative : si la livraison arrive vide, la preuve
   échoue et le script concluait à tort. Corrigé : trois tentatives, et après trois réponses vides la ligne
   dit `NO-VERDICT` — jamais lu comme une preuve. *Mesuré le 12/12 : 0 livraison vide en 300 tentatives sur un
   serveur au repos ; celle vue le 11/12 était juste après un démarrage. La reprise reste, elle est peu coûteuse.*

Les détails corrigés : le verrou `$PGDATA` sous `set -u` (le script sortait en 127 au lieu de refuser) ;
le `--rollback` sur un conteneur jamais plafonné (il sortait en 1 au lieu de 3) ; l'en-tête et l'usage des
deux scripts (ils annonçaient des options qui n'existaient pas) ; le rechargement dont le statut était
ignoré ; la sauvegarde copiée à moitié (une sauvegarde tronquée parmi les sauvegardes, et un fichier vide
passe le contrôle de syntaxe) ; le verrou de rotation du mot de passe d'administration (production + un autre
fichier `.env` : le nouveau mot de passe aurait été stocké ailleurs et le fichier de production serait resté
faux) ; le retrait d'un rôle qui tient encore des sessions TCP (il est mesuré, les sessions sont listées, et
`--sessions-remain` prend la coupure telle quelle) ; `NOTHING TO DO` qui n'affirmait rien ; l'exit code du
`--check` (0 pour une exécution qui serait refusée) ; la longueur du nom de rôle (63 octets PostgreSQL) et
la lettre de lecteur d'une machine ; `has_table_privilege` avec une liste séparée par des virgules (**ANY** :
un rôle ne détenant que SELECT passait le test des quatre droits — mesuré le 12/12) ; le fichier « pending »
écrit **avant** que le rôle existe ; le piège d'interruption (INT, TERM, HUP) qui prend back ce que le run a
créé ; l'existence du rôle vérifiée après `CREATE ROLE` ; la preuve de l'absence d'un rôle supprimé (le
« n'existe pas » et le « mot de passe refusé » sont deux choses différentes) ; l'instruction d'administration
prouvée sur la base du store et non sur `postgres` ; la preuve que le retrait a bien eu lieu, lue dans le
**fichier en vigueur** et non dans le code de retour du script ; le code de retour de la sonde de
poignée de main ; la sonde de l'étape 1 qui mesurait le compte partagé alors qu'il est hors de la liste (elle
bascule sur le socket local, et le dit) ; la sonde de l'étape 1 qui exigeait l'absence de toute appartenance
(le groupe `store_fleet` en est une, attendue dès l'étape 2) ; le chemin TCP de la preuve de l'administration
choisi **par mesure** (un mot de passe volontairement faux doit être refusé d'abord, sinon le chemin ne
prouve rien).

Rejoué sur le conteneur jetable après les corrections : création de siège avant / sous le plafond / après le
geste 8 ; retrait d'un siège et du groupe ; installation, mise à jour, `NOTHING TO DO`, `--rollback` (jusqu'au
fichier d'avant le plafond), `--rollback-all` ; refus de la liste vide ; garde des sessions (refus avec la
liste des sessions, puis coup assumé avec `--sessions-remain`) ; refus de `--check` (exit 1) ; **interruption
à quatre délais** (rien ne reste derrière, à chaque fois) ; interruption pendant un changement de liste (le
fichier reste entier et valide, 0 erreur de parsing) ; sonde de poignée de main avant / après le geste 8 ;
balayage complet en mode rehearsalé ; sonde de l'étape 1 en TCP et sur socket (**14/14**).

Le balayage et la sonde de poignée de main acceptent maintenant des paramètres (`-Container`,
`-PublishedPort`, `-PublicHost`, `-PublicPort`) : sans eux, la répétition du balayage ne pouvait se faire que
sur la production — ce qui est précisément ce que l'incident du 11/12 a montré comme dangereux.

## Retour arrière — l'ordre

Chaque geste a le sien ; ils se jouent dans cet ordre, car chacun suppose le précédent défait :

| À défaire | Commande | Effet |
| --- | --- | --- |
| Le geste 8 | `apply-5072-step2-hba.sh --apply --allow-role unified_store` | le compte partagé revient sur la liste (mesuré) |
| Un siège | `create-seat-role.sh --seat-path … --remove --container postgres_production --allow-production` | sorti de la liste d'abord (refus prouvé, **lu dans le fichier en vigueur**), sessions closes, rôle supprimé, absence prouvée |
| Le plafond | `apply-5072-step2-hba.sh --rollback --container postgres_production --allow-production` (dernier changement) ou `--rollback-all` (tout le plafond) | fichier d'origine restauré, règle ouverte de retour |
| Le groupe | `create-seat-role.sh --remove-group --container postgres_production --allow-production` | droits retirés en une transaction ; refusé tant qu'un siège existe |
| L'étape 1 | `apply-5072-step1-production.sh rollback` | **refusé** tant qu'un siège, le groupe ou le plafond sont en place |

Sur la production, chacun de ces gestes porte `--allow-production` **et** `--container postgres_production` :
la commande de retour arrière imprimée par le script porte les deux (mesuré, 12/12).

**Ce que `--rollback` restaure, et pourquoi c'est plus précis qu'avant** : la sauvegarde la plus récente
**restaurable** — non vide, lisible, différente du fichier en vigueur, et une liste d'accès dont chaque rôle
existe encore, peut se connecter et n'est pas superutilisateur. Une sauvegarde qui ne qualifie pas est
**sauteée**, avec la raison en clair. Deux cas particuliers :

- une sauvegarde **d'avant le plafond** est restaurable : c'est le fichier que le conteneur avait. Le script
  l'annonce alors par un `WARN` explicite — le plafond est **retiré**, la surface TCP redevient la règle
  ouverte de l'image, et tout rôle du store redevient joignable ;
- une sauvegarde **égale au fichier en vigueur** est sautée : le changement qu'elle précédait est déjà défait.

Si aucune sauvegarde ne qualifie, le script répond `NOTHING TO UNDO` et **n'écrit rien** (exit 0).

## Le plan, geste par geste — à soumettre au user avant application

| # | Geste | Qui | Coupure pour les sièges | Retour arrière |
| --- | --- | --- | --- | --- |
| 1 | Créer `store_fleet` (`NOLOGIN`), y porter les droits, `unified_store` en devient membre | lane serveur | aucune | `--remove-group` (une fois les sièges partis) |
| 2 | Créer `seat.<machine>.<workspace>` et son mot de passe, **avec sa place sur la liste d'accès** quand le plafond est en place | lane serveur | aucune | `--remove` |
| 3 | Remettre le fichier de crédentials au siège par le chemin convenu (RooSync GDrive), **jamais** par un tableau de bord | lane serveur → siège | aucune | sans objet |
| 4 | Le siège remplace `UNIFIED_STORE_PG_URL` et relance son MCP | siège | **quelques secondes** (reconnexion du pool) | retour à l'ancienne URL |
| 5 | Vérifier dans `pg_stat_activity` que les sessions du siège portent le nouveau rôle | lane serveur | aucune | sans objet |
| 6 | Répéter 2 → 5 pour chaque siège | les deux | — | — |
| 7 | Installer le plafond (s'il n'est pas déjà en place) : le compte partagé est sur la liste, rien ne change pour un siège non basculé | lane serveur | aucune (rechargement, pas de redémarrage) | `--rollback-all` |
| 8 | Retirer `unified_store` de la liste d'accès, les neuf sièges étant basculés et vérifiés | lane serveur | **immédiate** pour un siège qui aurait raté la bascule | `--apply --allow-role unified_store` (mesuré) |

**Deux ordres sont possibles**, et la question est au registre (`Q-PG-4`) :

- **(a) le pilote d'abord** — un siège reçoit son rôle et bascule **sans** plafond ; quand il est vérifié, le
  plafond s'installe avec lui sur la liste ; chaque siège suivant est un seul geste. *Recommandé par la
  lane* : la bascule d'un siège est validée sur le cas le plus simple, et le pilote sert de preuve au
  plafond.
- **(b) le plafond d'abord** — le port public est fermé à tout sauf au store dès le début (151 tentatives de
  noms de rôle en 16 heures, mesuré) ; le pilote est alors le premier siège créé sous le plafond.
- **(c) attendre** — rien n'est appliqué.

**Ce qui n'est pas dans le plan** : la fermeture de la redirection NAT. Elle dépend du volet réseau
(`myia-po-2023:IISManagement`) et du chemin privé, qui reste à choisir. Le user a tranché sur l'itinérance
(Q-pg-2) : pas de liste d'adresses autorisées.

### Qui porte quoi

| Volet | Lane |
| --- | --- |
| Créer les rôles, vérifier côté serveur, jouer les retours arrière | `myia-ai-01:postgres` |
| Modifier la chaîne de connexion sur chaque siège | chaque siège, dans son `.env` |
| Le modèle de chaîne et l'éventuel réglage TLS par défaut du client | `roo-extensions` (code de `roo-state-manager`) |
| La redirection de port du port 5432 vers ai-01 | `myia-po-2023:IISManagement` |
| Le chemin réseau privé pour les sièges hors du réseau local et pour l'usage en itinérance | à recenser, puis à choisir |

## Les commandes, mot pour mot

Les sept fichiers de cette étape sont dans le dépôt :

| Fichier | Rôle |
| --- | --- |
| `myia_postgres/scripts/security/create-seat-role.sh` | le rôle nominatif d'un siège : création, `--remove`, `--remove-group`, `--check` |
| `myia_postgres/scripts/security/apply-5072-step2-hba.sh` | le plafond `pg_hba` : `--check`, `--apply` (installation et mise à jour de la liste), `--rollback`, `--rollback-all`, `--sessions-remain` |
| `myia_postgres/scripts/security/cap-with-seat.sh` | donne au script du plafond le mot de passe d'un siège, lu dans **son** fichier, sans l'afficher |
| `myia_postgres/scripts/security/apply-5072-step1.sh` et `…-production.sh` | l'étape 1, jouée en production ; son retour arrière est gardé |
| `myia_postgres/scripts/security/rotate-store-admin-password.sh` | la rotation du mot de passe d'administration (`--check` pour la preuve seule) |
| `myia_postgres/scripts/monitoring/pg_handshake_probe.ps1` | les deux poignées de main PostgreSQL de la surveillance, avec leurs paramètres (répétition sur conteneur jetable) |
| `myia_postgres/security/pg_hba.conf.pristine` | la référence : copie bit à bit du `pg_hba.conf` de production avant le plafond (sha256 `31f65ccbe621d83a6ac98fad2428bc075a05a566a32bc869da7313b9e34a7349`) |

Sur la production, `<fichier siège>` est un fichier **neuf**, ignoré par git, hors de `myia_postgres/.env`
(par exemple `D:/postgres/.tmp/seat-<machine>-<workspace>.env`).

**(a) le pilote d'abord :**

```bash
# 1. le siège pilote, avant le plafond (le groupe, le rôle, les preuves, le fichier de crédentials)
bash myia_postgres/scripts/security/create-seat-role.sh --seat-path <machine>:<workspace> --check
bash myia_postgres/scripts/security/create-seat-role.sh --seat-path <machine>:<workspace> \
     --store-in <fichier siège> --allow-production
# 2. le siège remplace sa chaîne, relance son MCP, confirme ; la lane vérifie ses sessions (geste 5)
# 3. le plafond, avec le pilote sur la liste et prouvé par son propre mot de passe
bash myia_postgres/scripts/security/cap-with-seat.sh <fichier siège> seat.<machine>.<workspace> \
     --apply --container postgres_production --allow-role seat.<machine>.<workspace> \
     --probe-role seat.<machine>.<workspace> --allow-production
# 4. chaque siège suivant : un seul geste (rôle, place sur la liste, preuves, fichier)
bash myia_postgres/scripts/security/create-seat-role.sh --seat-path <machine>:<workspace> \
     --list-in-hba --store-in <fichier siège> --allow-production
```

**(b) le plafond d'abord :**

```bash
# 1. le plafond, la liste ne contenant que le compte partagé : rien ne change pour les sièges
bash myia_postgres/scripts/security/apply-5072-step2-hba.sh --check --container postgres_production
bash myia_postgres/scripts/security/apply-5072-step2-hba.sh --apply --container postgres_production --allow-production
# 2. chaque siège, le pilote en premier : un seul geste (rôle, place sur la liste, preuves, fichier)
bash myia_postgres/scripts/security/create-seat-role.sh --seat-path <machine>:<workspace> \
     --list-in-hba --store-in <fichier siège> --allow-production
```

**Le geste 5 — qui se connecte encore avec le compte partagé** (lecture seule) :

```bash
docker exec postgres_production psql -X -At -h /var/run/postgresql -U store_admin -d unified_store \
     -c "select usename, coalesce(application_name,'-'), count(*) from pg_stat_activity where backend_type='client backend' and pid<>pg_backend_pid() group by 1,2 order by 1,2"
```

**Le geste 8** — seulement quand la ligne `unified_store` n'apparaît plus, les neuf sièges étant vérifiés
sous leur rôle :

```bash
bash myia_postgres/scripts/security/cap-with-seat.sh <fichier d'un siège> seat.<machine>.<workspace> \
     --apply --container postgres_production --drop-role unified_store \
     --probe-role seat.<machine>.<workspace> --allow-production
```

Le script **refuse** ce geste tant que le compte partagé tient une session ouverte en TCP : chaque session
serait refusée à sa prochaine connexion, et les sièges qui n'ont pas basculé cesseraient d'écrire. Les
sessions en cause sont **listées** ; `--sessions-remain` prend la coupure telle quelle, une fois que le
basculement des neuf sièges est vérifié. Mesuré le 12/12 sur conteneur jetable : refus avec la liste
(`unified_store … active`), puis coup assumé avec l'avertissement.

Après le geste 8, la sonde de la surveillance lit `PG OK (access list)` sur les deux chemins : c'est l'état
attendu, **pas** une panne. Un `PG FAIL` dans cet état signifierait que le port public ne répond plus — le
restart unitaire du conteneur s'applique alors, comme avant.

**Un siège s'en va, ou a perdu son mot de passe** (il est alors recréé juste après) :

```bash
bash myia_postgres/scripts/security/create-seat-role.sh --seat-path <machine>:<workspace> --remove --allow-production
```

**La preuve, en lecture seule, à tout moment :**

```bash
bash myia_postgres/scripts/security/apply-5072-step2-hba.sh --check --container postgres_production
bash myia_postgres/scripts/security/rotate-store-admin-password.sh --check
```

**Le mot de passe d'un siège, remis en un seul fichier neuf** — le script écrit d'abord
`<fichier>.pending`, puis le renomme sur `<fichier>` à la fin : une exécution interrompue laisse les
identifiants **sur le disque**, pas nulle part. Le fichier `pending` est effacé quand le rôle est remis ou
quand le mot de passe est livré. Le fichier et son jumeau `.pending` doivent tous deux être ignorés par git :
le script le refuse sinon.

**La fin d'une exécution interrompue** : le script prend back ce qu'il a créé (rôle sorti de la liste d'accès,
rôle supprimé, groupe supprimé s'il était de ce run) et dit `nothing of this run is left` ; si l'annulation
n'aboutit pas, il sort en 5, dit ce qui reste, et **garde** le fichier `pending` (il porte le mot de passe).
Mesuré le 12/12 à quatre délais d'interruption : rien ne restait derrière à chaque fois.

### Décision déjà rendue, à ne plus redemander

Pas de liste fixe d'adresses autorisées : le user travaille en itinérance (Q-pg-2).

## Ce qui n'est pas réglé

- **Le chemin du fichier de crédentials jusqu'au siège** : la règle est posée (aucun secret dans un canal lu
  par un agent), le chemin exact sur le disque partagé RooSync reste à convenir avec
  `myia-ai-01:roo-extensions`, propriétaire de RooSync. **Supposé, non vérifié.**
- **Le journal des connexions** (`logging_collector`, `log_connections`) demande un redémarrage propre du
  conteneur (environ 2 minutes, mesure du 2026-12-11) : à faire dans une fenêtre annoncée, une fois les sièges
  nommés. Sans lui, une connexion réussie ne laisse pas de trace dans le journal.
- **`STORE_ADMIN_PASSWORD` vit dans `myia_postgres/.env`**, que `docker compose` lit : la valeur entre dans
  l'environnement du conteneur à sa prochaine recréation. Signalé le 11/12, **non changé** (ce serait un
  geste sur le fichier de composition).
- **Après le geste 8, le script du plafond ne prouve un siège que s'il a son mot de passe.** Sans fichier de
  siège, les lignes `PROOF | NOT TAKEN` le disent ; le script du plafond se compare alors sur le compte
  partagé, qui est refusé par la liste. Un fichier de siège perdu n'est pas recherché : le siège est retiré
  puis recréé.
- **(b) au sens du réseau** — le port n'est plus publié vers Internet, les sièges passent par le réseau
  privé — n'est pas appliqué et ne dépend pas de cette lane seule.
