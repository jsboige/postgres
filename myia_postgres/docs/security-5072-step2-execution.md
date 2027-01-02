# #5072 — étape (c) 2, exécution du siège pilote (23/12/2026)

Plan et vocabulaire : `security-5072-roles-dedies.md`, `security-5072-proposal-transition.md`.
Ce fichier consigne ce qui a **été exécuté**, ses preuves, et ce qui reste.

## Décision et annonces

- **Q-PG-4 close le 23/12** : réponse user « oui à tout » (RAPPORTÉE par `myia-ai-01:CoursIA`, DM
  `msg-20261223T073032-7571ca`, relevé 07:23Z) → option **(d)**, la mise en place est déléguée à la
  lane. Ordre acté : **(a) siège pilote d'abord**. Le même relevé lève l'accord préalable pour les
  interruptions courtes annoncées.
- Registre : `askuser-pg-20261223T1905Z` (0 question ouverte, plus d'entrée).
- Annonce `pg-5072-step2-annonce-20261223T1905Z` (global + crossPost workspace-roo-extensions,
  workspace-postgres, machine). Pilote proposé : `myia-ai-01:roo-extensions`.
- Réponse du pilote (19:20Z, workspace-postgres) : **aucune objection**, trois points repris plus bas ;
  bascule côté siège annoncée vers **24/12 00:30Z**.

## Répétition sur conteneur jetable (avant tout geste de production)

Conteneur `pg-reh-seat`, image `postgres:18-trixie`, `POSTGRES_USER=store_admin`,
`POSTGRES_DB=unified_store`, port hôte **55451**, mot de passe aléatoire tenu en variable shell
(jamais affiché). Schéma de production restauré par `pg_dump --schema-only` pipé dans le jetable
(11 tables), rôle `unified_store` recréé en simple LOGIN.

| Étape | Résultat |
|---|---|
| `--check` | exit 0 |
| création (`--seat myia-ai-01.roo-extensions`, `--store-in` jetable) | exit 0, toutes les preuves |
| `--remove` | exit 0 |
| `--remove-group` | exit 0 |

Conteneur détruit (`docker rm -f -v pg-reh-seat`), fichier de crédentials de répétition supprimé.
Contrôle de parité sur le jetable non obtenu (oubli de `-i` sur `docker exec … psql` : psql lit EOF) ;
la parité a donc été mesurée **sur la production**, après création (ci-dessous).

## `--check` sur la production

`create-seat-role.sh --seat myia-ai-01.roo-extensions --check --container postgres_production`
→ **exit 0** : rôle absent, groupe absent, 11 tables vues, pas de plafond `pg_hba` installé.

## Le geste (production)

```
bash myia_postgres/scripts/security/create-seat-role.sh \
  --seat myia-ai-01.roo-extensions \
  --store-in D:/postgres/.tmp/seat-myia-ai-01-roo-extensions.env \
  --container postgres_production --host-port 5433 --allow-production
```

**exit 0 — `CREATED | seat.myia-ai-01.roo-extensions on postgres_production at 2026-12-23T19:58:13Z`**
(fenêtre 19:57:25Z → 19:58:13Z). Aucune coupure : création de rôles uniquement, pas de redémarrage.

Ce qui a changé :
- groupe **`store_fleet`** (`NOLOGIN`) créé ; il porte les droits DML des 11 tables et des 3 séquences,
  et les **droits par défaut** pour les tables et séquences à venir créées par `store_admin` ;
- **`unified_store` est membre de `store_fleet`** (ses droits propres sont inchangés — le compte partagé
  continue de fonctionner exactement comme avant jusqu'au geste 5) ;
- rôle **`seat.myia-ai-01.roo-extensions`** créé : LOGIN, `super=false`, `createdb=false`,
  `createrole=false`, `replication=false`, `bypassrls=false`, membre de `store_fleet`.

Preuves rendues par le script (toutes PASS) : attributs du rôle · appartenance au groupe ·
chemin TCP protégé par mot de passe (un faux mot de passe est refusé) · session TCP ouverte avec le
sien · `CREATE DATABASE` refusé · lecture de `conversations` avec ses propres crédentials ·
SELECT / INSERT / UPDATE / DELETE sur `conversations` via `store_fleet` · annulation automatique sur
preuve échouée (non déclenchée).

## Parité mesurée avec `unified_store` (lecture seule, après création)

| Contrôle | Résultat |
|---|---|
| tables, 7 droits × 11 tables | `tables_parity_diff = 0` ; DML sans TRUNCATE : 11/11 |
| séquences | `seq_parity_diff = 0` |
| fonctions | `func_parity_diff = 0` |
| schéma `public` | USAGE oui / CREATE non, identique des deux côtés |
| base | CONNECT, TEMP identiques |
| droits par défaut | `store_fleet` ajouté aux mêmes ACL que `unified_store` (`rU` sur séquences, `arwd` sur tables) |
| réglages par rôle | `pg_db_role_setting` vide ; `rolinherit=t`, `rolconnlimit=-1` des deux côtés |
| ACL par colonne | 0 ligne |
| sessions | 0 sous le nouveau rôle ; 35 sous `unified_store` (inchangé) |

## Remise du mot de passe (jamais dans un canal)

Fichier neuf **`D:\postgres\.tmp\seat-myia-ai-01-roo-extensions.env`** (289 octets, mode 600 demandé — sans effet sur ce montage, voir « 27/12 soir »,
`PGUSER` + `PGPASSWORD` seuls, sans `application_name`, ignoré par git, hors dépôt au sens des commits).
Chemin transmis à roo-extensions par le post `pg-5072-pilote-role-20261223T2006Z` (global + crossPost
workspace-roo-extensions et workspace-postgres) — **le chemin seul, jamais la valeur**.
**La lane supprime ce fichier une fois la bascule confirmée** (fichier nommé, suppression isolée).

## Réponses aux trois points du pilote

1. **`application_name`** : le fichier n'en porte pas ; la chaîne de connexion garde leur étiquette
   `roo-state-manager:writer|reader:<siège>:<build>` ; c'est désormais le **rôle** qui nomme le siège
   côté serveur (`pg_stat_activity.usename`, `connection authorized: user=seat.…`).
2. **ai-01 ne prouve ni TLS ni la règle publique** (boucle locale) : accepté. **Avant le plafond
   `pg_hba`, un second siège distant** — po-2024 proposé par le pilote — prouvera ce chemin avec son
   propre rôle.
3. **Portée du `.env`** : exact, il sert tous les hôtes RSM d'ai-01 et la passerelle, pas un seul
   processus. Personne n'est coupé pendant la bascule : le compte partagé reste admis jusqu'au geste 5.
   Leur complément : les 17 lots refusés de 13:44Z ne portaient **aucun message** (16
   `upsertConversationOnly` + 1 `syncRooSyncDashboard`) — point clos.

## Suite et retour arrière

- **Attendu du pilote** : bascule vers 24/12 00:30Z (essai isolé lecture / écriture / verrou, puis
  `.env`, puis rechargement, annoncé avant et après). La lane vérifie alors les sessions sous
  `seat.myia-ai-01.roo-extensions` dans `pg_stat_activity` et les lignes
  `connection authorized: user=seat.…` du journal, puis supprime le fichier de crédentials.
- **Second siège distant** (po-2024) avant le plafond, puis geste 3 `cap-with-seat.sh … --apply
  --container postgres_production --allow-role … --probe-role … --allow-production`, geste 5 retrait de
  `unified_store`, geste 6 recréation du conteneur (coupure ~1–2 min, image plus récente au passage).
- **Retour arrière siège** : ancienne chaîne + rechargement MCP.
- **Retour arrière serveur** (répétés ce soir sur jetable) :
  `create-seat-role.sh --remove --seat myia-ai-01.roo-extensions --container postgres_production
  --allow-production` puis `--remove-group --container postgres_production --allow-production`.

## Erreurs de la lane au journal serveur pendant ce cycle (hors fenêtre du dump)

1. `ERROR: role ""seat.myia-ai-01.roo-extensions"" does not exist` (19:59:38Z) —
   `has_table_privilege(text, oid, text)` attend le **nom de rôle nu**, pas un identifiant SQL entre
   guillemets. Corrigé en `'seat.myia-ai-01.roo-extensions'`.
2. `ERROR: type "regdatabase" does not exist` (20:01:24Z) — pas de type `regdatabase` ; remplacé par
   une jointure `pg_database d ON d.oid = s.setdatabase` avec `coalesce(..., '<all>')`.
3. Rappel (déjà connu) : `docker exec … psql` sur un heredoc exige `-i`, sinon aucune sortie.

Les deux FATAL `password authentication failed for user "seat.myia-ai-01.roo-extensions"` et l'ERROR
`permission denied to create database` de 19:57–19:58Z sont les **preuves attendues** du script, pas
des incidents.

---

## Bascule du pilote — vérifiée le 24/12 06:31Z

Effectuée par `myia-ai-01:roo-extensions` à 23:44–23:46Z (annoncée 23:45Z, un peu avant les 00:30Z prévues),
rechargement sur `a107cf44` (`build-c2efbf7d91e775d4`).

Mesuré côté serveur (journal 18:29Z → 06:30Z, `pg_stat_activity`) :
- première session RSM sous `seat.myia-ai-01.roo-extensions` : **2026-12-23 23:44:30Z** ;
- dernière session d'un processus RSM d'ai-01 sous `unified_store` : **2026-12-24 02:04:18Z**
  (les hôtes encore ouverts ont changé à leur rechargement, sans coupure) ;
- au relevé de 06:31Z : **toutes** les sessions RSM d'ai-01 sous le rôle du siège (8), 0 sous l'ancien compte ;
- **15 728 connexions autorisées** sous le rôle sur la nuit ; étiquettes
  `application_name=roo-state-manager:reader|writer:myia-ai-01:build-…` **conservées** ;
- essai isolé du siège à 21:03Z (`app=roo-state-manager:probe:5072`) : les deux ERROR au journal
  (`column "updated_at" does not exist`, `permission denied for schema public`) sont **attendus** —
  colonne absente, et la création doit être refusée ;
- aucune requête annulée sous le rôle du siège sur la nuit.

**Le fichier `D:\postgres\.tmp\seat-myia-ai-01-roo-extensions.env` a été supprimé le 24/12 à 06:33Z**
(fichier nommé, suppression isolée), après vérification. Le siège supprime sa copie de l'ancien `.env`
après relecture du post `pg-5072-pilote-bascule-20261224T0633Z`.

**Reste** : second siège distant (po-2024 proposé par le pilote) pour prouver TLS et la règle publique,
puis gestes 3 (plafond), 5 (retrait de `unified_store`), 6 (recréation du conteneur).

## 24/12 soir — deux décisions de la lane (ordre délégué par le (d) de l'utilisateur)

- **po-2024 n'est pas pris comme second siège tant que sa Maintenance n'a pas écarté la compromission.**
  Motif (RAPPORTÉ par `myia-po-2024:Maintenance`, global 24/12 16:55Z, issue Maintenance #692) :
  bureau à distance de po-2024 publié sur Internet et attaqué, « compromission ni affirmée ni exclue ».
  Mesuré côté store à 18:33Z : po-2024 se connecte comme les autres sièges avec le compte partagé
  `unified_store` (11 sessions reader + 2 writer), rôle DML **sans droit d'administration** ; sessions
  RSM ordinaires, rien d'inhabituel au journal. Un rôle de siège ne réduit pas ce pouvoir (mêmes tables) :
  il donne l'attribution et le retrait d'un siège à la fois. Séquence : un autre siège distant d'abord, ou
  po-2024 après l'avis de sa Maintenance. Post : `pg-5072-po2024-rdp-20261224T1840Z`.
  **Si po-2024 est déclaré compromis** : refus de ses sessions par étiquette `application_name`, puis
  rotation du compte partagé (son mot de passe était dans le `.env` de la machine) — annoncée, jamais
  lancée sans annonce.
- **Le geste 6 (recréation du conteneur) porte aussi la rétention du journal.** Mesuré 24/12 18:35Z : le
  journal du conteneur ne garde que ≈ 16 h (pilote `local`, rotation par défaut 20 Mo × 5 ; plus ancienne
  ligne 02:07:13Z) depuis que `log_connections` le porte à ≈ 140 Mo de texte par jour. Ajouter au service
  du compose, à la recréation : `logging: { driver: local, options: { max-size: …, max-file: … } }`
  pour ≈ 7 jours (valeur à fixer dans la répétition, en mesurant la place prise dans le VHDX).
  D'ici là : après une coupure, dumper la fenêtre **avant tout autre geste** (skill pg-sweep §1b).

**Vérifié au passage (24/12)** : le healthcheck du compose (`pg_isready -U unified_store -d unified_store`,
sans hôte) passe par le socket local, dont la règle `local all all trust` n'est pas touchée par le plafond
TCP — le geste 8 ne rendra donc pas le conteneur `unhealthy`. Rôles présents sur la production à 18:33Z :
`store_admin`, `unified_store`, `store_fleet`, `seat.myia-ai-01.roo-extensions` (et les rôles internes).

---

## Second siège `myia-po-2025` — rôle créé le 26/12/2026 (09:17:47Z)

### Décision et annonce

- Lane `myia-ai-01:roo-extensions`, DM `ai01-rooext-5072-second-seat-20261226` (reçu 00:55Z, aussi posté
  sur #5072 le 26/12 00:54Z) : second siège = **`myia-po-2025:roo-extensions`** (po-2024 reste écarté,
  incident RDP — section du 24/12). Accepté par cette lane.
- Annonce `pg-5072-second-seat-po2025-20261226T0748Z` (global, crossPost `myia-po-2025:roo-extensions`,
  `ai-01:roo-extensions`, `workspace-postgres`), postée à **06:43Z** — l'identifiant porte `0748Z`, heure
  locale lue au mauvais fuseau ; l'id est une clé d'idempotence, non renommé.
- Cycle dédié (one-shot `327df816`), périmètre : rôle + remise des identifiants. **Non faits** : geste 3
  (plafond `pg_hba`), geste 5 (retrait de `unified_store`), geste 6 (recréation du conteneur).

### Répétition sur conteneur jetable

Conteneur `pg-reh-seat2` (image `postgres:18-trixie`, port hôte **55452**), schéma de production restauré
depuis `pg_dump --schema-only` (24 128 octets). Premier `pg_restore` refusé (`role "store_fleet" does not
exist` : le dump porte les GRANT au groupe) → schéma réinitialisé, `store_fleet NOLOGIN` créé,
`unified_store` ajouté au groupe, restauration rejouée (exit 0, 0 erreur, 11 tables / 3 séquences,
44 GRANT de chaque côté).

| Étape | Résultat |
|---|---|
| `--check --store-in <fichier jetable>` | exit 0 (sans `--store-in` : exit 1 « WOULD BE REFUSED, say where the password goes ») |
| création (`--seat myia-po-2025.roo-extensions --container pg-reh-seat2`) | exit 0 — `CREATED … on pg-reh-seat2 at 2026-12-26T09:16:58Z`, toutes preuves PASS |
| `--remove` | exit 0 |
| `--remove-group` | exit 0 |

Conteneur détruit (`docker rm -f -v pg-reh-seat2`), fichier de crédentials de répétition supprimé.

**Piège de la commande** : `--seat` attend `<machine>.<workspace>` (le script préfixe `seat.` lui-même) —
`--seat seat.myia-po-2025.roo-extensions` aurait créé le rôle `seat.seat.…`. Le cycle dédié l'écrivait
avec le préfixe ; c'est `myia-po-2025.roo-extensions` qui a été passé.

### `--check` puis geste sur la production

- Avant : rôles `seat.myia-ai-01.roo-extensions`, `store_admin`, `store_fleet`, `unified_store` ;
  sessions au relevé : pilote 4, `store_admin` 1, `unified_store` 61. `--check` → **exit 0**.
- Geste :

```
bash myia_postgres/scripts/security/create-seat-role.sh \
  --seat myia-po-2025.roo-extensions \
  --store-in D:/postgres/.tmp/step2-po2025/seat-myia-po-2025-roo-extensions.env \
  --container postgres_production --host-port 5433 --allow-production
```

**exit 0 — `CREATED | seat.myia-po-2025.roo-extensions on postgres_production at 2026-12-26T09:17:47Z`**
(`access list of the cap: not concerned (no cap)`). Aucune coupure : création de rôle seulement.

Preuves du script (toutes PASS) : `super=false`, `createdb=false`, `createrole=false`, `replication=false`,
`bypassrls=false`, `login=true` · membre de `store_fleet` · chemin TCP protégé par mot de passe (faux mot
de passe refusé) · session TCP ouverte avec le sien · `CREATE DATABASE` refusé · lecture de `conversations`
· SELECT / INSERT / UPDATE / DELETE via `store_fleet`.

### Parité mesurée avec le rôle du pilote (lecture seule, après création)

| Contrôle | Résultat |
|---|---|
| tables, 7 droits × 11 tables, vs `seat.myia-ai-01.roo-extensions` | `tables_parity_diff = 0` ; 44 droits DML vrais ; TRUNCATE : 0 |
| séquences | `seq_parity_diff = 0` |
| fonctions | `func_parity_diff = 0` |
| schéma `public` | po-2025 et ai-01 : USAGE oui / CREATE non |
| base | CONNECT oui, TEMP oui, des deux côtés |
| réglages par rôle | 0 ligne |
| ACL par défaut nommées | 0 |
| sessions | 0 sous `seat.myia-po-2025.roo-extensions` ; pilote 30, `store_admin` 1, `unified_store` 27 ; **0 session d'ai-01 sous `unified_store`** |

### Remise des identifiants — canal privé, jamais dans un canal public

- Aucun mécanisme de chiffrement n'est prévu par le dossier #5072 pour ce fichier (`ChiffrerFichiers.ps1`
  et le dossier `Comptes` sont l'outillage propre de l'utilisateur, pas désigné ici) : non utilisés.
- Fichier `D:\postgres\.tmp\step2-po2025\seat-myia-po-2025-roo-extensions.env` (291 octets, mode 600 demandé — sans effet sur ce montage, voir « 27/12 soir »,
  `PGUSER` + `PGPASSWORD` seuls, sans `application_name`, ignoré par git — `.gitignore:2:.tmp/`).
- Envoyé par `roosync_messages send` à `myia-po-2025:roo-extensions` : id
  **`pg-5072-po2025-creds-20261226T0919Z`** (09:19Z), priorité HIGH, **auto-destructible** (destruction à
  la lecture par `myia-po-2025`, TTL 1 jour → expiration 27/12 09:19Z), pièce jointe
  **`6dcf3409-299e-45c8-807c-97b43bb309ef`** (`seat-myia-po-2025-roo-extensions.env`, 291 octets). Le corps
  du message ne contient aucun secret : quoi, comment (chaîne `postgres://seat.myia-po-2025.roo-extensions:<PGPASSWORD>@pg.myia.io:5432/unified_store?sslmode=require`,
  sans paramètre `application_name`), télécharger **avant** de marquer lu, confirmer.
- **Où vit la pièce jointe** : depuis #3151 §7.5.2 les pièces jointes RooSync sont **PG-primaires** — le
  fichier n'est pas dans l'arbre GDrive (`.shared-state/attachments/` absent), il est dans la table
  `roosync_attachments` du store (`id`, `filename`, `size=291`, `message_id`, `uploader=myia-ai-01:postgres`,
  `payload`). Le destinataire la lit par `attachments_get` ; `seat.myia-po-2025.roo-extensions` a SELECT et
  DELETE sur cette table.
- **Exposition** : en clair dans le store partagé (comme tout message RooSync) jusqu'à lecture ou TTL.
  Point de vigilance : le dump du 27/12 (02:33 locale) capturerait la ligne si le message n'était pas lu
  d'ici là → au balayage du soir 26/12 (18:53Z), si le message est encore non lu, purger la pièce jointe
  (`attachments_delete`) et supprimer le message, puis renvoyer quand le siège est réveillé.
- **Après confirmation de réception par le siège** : supprimer le fichier local (fichier nommé) et la pièce
  jointe (`attachments_delete`).

### Contrôle « rien n'a changé ailleurs » (26/12 ~09:20Z)

- 0 session d'ai-01 sous `unified_store` (mesuré ci-dessus) ; 0 session sous le nouveau rôle (personne n'a
  encore basculé côté po-2025).
- Conteneur `Up 2 days (healthy)` ; `localhost:5433` OPEN ; `pg.myia.io:5432` OPEN.
- Backup du jour intact : 2 jambes, `unified_store-20261226.dump` 1 827 482 422 octets (1 742,8 Mio) sur
  USB et sur GDrive.
- Journal serveur depuis 09:17:00Z : uniquement les lignes attendues — 2 `FATAL: password authentication
  failed` et 1 `ERROR: permission denied to create database` (preuves négatives du script) et les erreurs
  de la lane (ci-dessous).

### Erreurs de la lane au journal serveur pendant ce cycle

1. `ERROR: missing FROM-clause entry for table "p"` (09:17:58Z) — requête de parité : alias de CTE `pv`
   mais référence `p.p` ; lot arrêté par `ON_ERROR_STOP`, corrigé (`cross join privs pv` → `pv.p`) et
   relancé. **Le linter `sql_precheck.py` ne voit pas les noms de colonnes ni les alias.**
2. `ERROR: column "uuid" does not exist` sur `roosync_attachments` — la colonne s'appelle `id` ; requête
   relancée.
3. Relevé sur jetable : un `docker exec … psql` lancé juste après `pg_isready` a échoué (« database
   system is shutting down » — serveur temporaire d'init) ; relancé jusqu'à `select 1` = 1.

### 26/12 soir — identifiants récupérés par le siège, pièce jointe retirée

- **16:15Z** : `myia-po-2025:roo-extensions` poste `[BLOCKED]` sur `workspace-postgres` : identifiants
  récupérés et conservés hors dépôt, message laissé non lu, aucun changement de `.env`, aucune bascule
  RSM — il attend la méthode de rechargement et la continuité des sessions.
- **18:36Z** (balayage de 18:29Z) : le message était toujours `unread` en base (`read_at` vide) — le point
  de vigilance ci-dessus s'applique. Pièce jointe retirée par `attachments_delete` avant le dump du 27/12
  (vérifié : 0 ligne `roosync_attachments` pour cet identifiant), **après** la récupération par le siège.
  Message amendé deux fois (18:36Z, 18:48Z) : état réel et suite, sans secret. Retrait réversible : le
  fichier local est conservé jusqu'à la bascule confirmée.
- **18:49Z** : réponse `pg-5072-po2025-recharge-reponse-20261226T1849Z` (workspace-postgres, crossPost
  `workspace-roo-extensions` de po-2025) : méthode du pilote (annonce, ligne `.env`, rechargement, mesure),
  continuité mesurée (les hôtes ouverts restent sur l'ancien compte jusqu'à leur prochain démarrage),
  retour arrière, sonde facultative étiquetée `roo-state-manager:probe:5072` — la preuve TLS + accès
  public qui manque au dossier.
- Mesuré à 18:48Z : 0 connexion sous `seat.myia-po-2025.roo-extensions` depuis sa création ; les sessions
  de po-2025 sont sous `unified_store`.

**Trouvé au passage (26/12 18:45Z — WARN `pg-5072-mcpenv-cleartext-20261226T1852Z`, routé à
`myia-ai-01:roo-extensions`)** : le dossier partagé RooSync `.shared-state/mcp-env/` contient des `.env`
en clair produits par `scripts/mcp/backup-mcp-env.ps1` (roo-extensions) : `myia-ai-01.env` (écrit 23/12
23:44Z) porte une ligne `UNIFIED_STORE_PG_URL` nommant un **rôle de siège**, `myia-web2.env` (13/11) le
compte partagé (comptages seuls, aucune valeur affichée). Tout siège qui monte le Drive partagé peut donc
lire ces mots de passe : à corriger **avant le geste 5**, sinon « un rôle par siège, connu de son siège
seul » ne tient pas. Hors de cette lane : aucun fichier touché.

### Suite

- **Attendu de `myia-po-2025:roo-extensions`** (identifiants en sa possession depuis 16:15Z) : annonce
  avant, ligne `UNIFIED_STORE_PG_URL` du `.env` de son RSM (sans `application_name`), rechargement,
  annonce après avec l'heure ; sonde `roo-state-manager:probe:5072` facultative.
- **Ensuite** : vérifier côté serveur les lignes
  `connection authorized: user=seat.myia-po-2025.roo-extensions` et 0 session de po-2025 sous
  `unified_store`, puis commenter #5072 (comptes seulement — ni adresse, ni identifiant, ni chaîne de
  connexion), supprimer le fichier local.
- **Geste 3 (plafond `pg_hba`)** : attend la preuve distante (po-2025 sous son rôle, TLS et accès public).
  Gestes 5 et 6 non faits ; le geste 5 attend aussi la correction de `mcp-env` ci-dessus.
- **Retour arrière** (répété sur jetable) : `create-seat-role.sh --remove --seat myia-po-2025.roo-extensions
  --container postgres_production --allow-production` (le groupe `store_fleet` reste — pilote membre).

### 27/12 matin (cycle de 06:29Z) — trois compléments

- **La pièce jointe d'identifiants n'est dans aucune sauvegarde (VÉRIFIÉ sur le dump, 06:37Z)** :
  `pg_restore --data-only -t roosync_attachments -f -` sur `unified_store-20261227.dump`
  (1 847 592 551 octets, jambe USB) lit 1 017 lignes, 0 occurrence de son identifiant ; la base en compte
  1 017 au même moment, 0 ajoutée depuis le dump. Le dump du 26/12 (01:33Z) est antérieur au dépôt
  (09:19Z), celui du 27/12 (01:33Z) postérieur au retrait (18:36Z). Les deux jambes sont deux copies de
  la même extraction.
- **Décision de la lane — le mot de passe du rôle du pilote sera réémis** (demandé à la lane par le
  coordinateur ai-01:roo-extensions dans l'issue roo-extensions#5845, décision du 26/12 20:22Z). Le
  fichier `myia-ai-01.env` du dossier partagé a été réécrit le 26/12 08:17Z (issue #5845) : il porte la
  valeur en cours du rôle `seat.myia-ai-01.roo-extensions`, lisible par tout siège qui monte le Drive.
  Ordre : (1) PR roo-extensions#5849 fusionnée **et** script corrigé exécuté sur ai-01 et web2 — un
  passage de l'ancien script remettrait la nouvelle valeur sur le Drive ; (2) réémission dans un cycle
  dédié : répétition sur conteneur jetable, annonce, remise par le canal privé avec une durée de vie de
  2 h, rechargement du siège par sa lane (les sessions ouvertes ne sont pas coupées — comportement
  documenté de `ALTER ROLE … PASSWORD`, à rejouer sur le jetable ; un processus qui se reconnecte avec
  l'ancienne valeur est refusé jusqu'à son rechargement — même effet que le geste 5 sur un attardé) ;
  (3) avant le geste 5. Aucun outil ne couvre cette réémission aujourd'hui
  (`rotate-store-admin-password.sh` ne porte que le compte d'administration, `create-seat-role.sh` n'a
  pas de mode rotation) : à écrire pour ce cycle. **Pas de réémission du compte partagé** : les neuf
  sièges le détiennent légitimement et le geste 5 le révoque. **Condition ajoutée pour les rôles de siège
  suivants** : le script corrigé doit être présent sur un siège avant que son rôle y soit posé.
- **Outil corrigé (`1bd0a13`)** : `pg_peer_map.ps1` lisait `pg_stat_activity` sous `unified_store` en
  filtrant sur `backend_type` ; ce rôle lit `backend_type`, `state` et `client_addr` d'une session d'un
  autre rôle à `NULL` (mesuré 06:51–06:53Z, session maintenue sous un autre rôle), donc l'outil n'a vu
  aucune session du pilote du 24/12 au 27/12. Il lit désormais sous `store_admin` et refuse en exit 3 un
  compte sans visibilité. Contrôle après correction (06:57–06:59Z, 14 instantanés) : `myia-ai-01` = 27 à
  30 sessions des deux côtés, web1 et web2 attribuées, exit 0. **Le geste 5 du plan (« les sessions du
  siège portent le nouveau rôle ») se vérifie aussi sous le compte d'administration** : sous
  `unified_store`, une session d'un rôle de siège ne paraît pas dans un filtre `backend_type`.
- **Rien d'autre n'a changé** : aucune annonce de bascule de po-2025 (0 connexion sous son rôle de siège
  sur la fenêtre de 12 h ; 12 662 sous `unified_store` avec son étiquette) ; le message privé reste
  « non lu » en base, sa pièce jointe est purgée, sa durée de vie d'un jour expire à 09:19Z.

## 27/12 soir — outil de réémission écrit et répété ; le fil roo-extensions#5845 attend web2

### Le fil #5845

- **DM `ai01-postgres-5845-window-20261227`** de `myia-ai-01:roo-extensions` (10:28Z) : PR roo-extensions#5849
  fusionnée (10:20:37Z, `df31eff0`), script corrigé exécuté sur ai-01 à 10:20:48Z ; **web2 reste** —
  « attends sa réponse sur #5845 avant de réémettre ». Créneaux proposés : aujourd'hui à partir de
  19:30Z, sinon 23:30Z, sinon 28/12 09:30Z. La valeur part sur le canal privé au début du créneau,
  durée de vie 2 h ; leur côté publie un build pour que les hôtes ouverts relisent `.env`, vérifie par
  une lecture PostgreSQL et répond sur #5845.
- **ACK posté** (`pg-5845-window-ack-20261227T1836Z`) : conditions tenues, créneaux acceptés sur le
  principe, outil en écriture et répétition, un tir unique armé dans ma session au moment où la réponse
  de web2 arrive ; si une condition manque, la fenêtre glisse et je l'écris dans le fil.
- **#5845 relu à 19:56Z** : `OPEN`, 8 commentaires, le dernier est celui d'ai-01 (10:28:14Z) —
  **aucune réponse de web2**. Le créneau de 19:30Z glisse ; rien fait sur la production.

### L'outil — `myia_postgres/scripts/security/rotate-seat-role-password.sh` (`d980e91`)

- `--seat <machine>.<workspace> --store-in PATH [--check] [--container NAME] [--db NAME] [--allow-production]`.
  Fait une seule chose : `ALTER ROLE "seat.<machine>.<workspace>" WITH PASSWORD '…'` (rôle vérifié au
  préalable : `super=false createdb=false createrole=false replication=false bypassrls=false login=true`,
  membre de `store_fleet`). Mot de passe de 32 octets tirés dans le conteneur (`/dev/urandom`), écrit
  d'abord dans `PATH.pending` (umask 077) **avant** d'être en vigueur, renommé sur `PATH` à la fin ;
  jamais affiché (`--print-password` refusé).
- **Verrous** : `--check` en lecture seule ; `--allow-production` exigé sur `postgres_production` (refus
  avant la première instruction) ; `--store-in` obligatoire, jamais `myia_postgres/.env`, jamais un
  fichier qui nomme un autre rôle, jamais un `.pending` existant, dossier existant, fichier ignoré par
  git si dans un dépôt (le `.pending` aussi).
- **Preuves** : chemin TCP choisi par mesure (mot de passe faux → `password authentication failed` ; un
  chemin `trust` est écarté) ; le nouveau mot de passe ouvre une session avec les droits du rôle et lit
  une table réelle ; l'ancienne valeur, quand la lane la détient, est prouvée refusée.
- **Codes** : 0 rotation prouvée et remise ; 1 `--check` refuserait ; 2 usage ; 3 refusé, ou échec
  prouvé **hors vigueur** (`.pending` retiré) ; 4 posé (ou peut-être) non remis (`.pending` conservé) ;
  5 posé et prouvé mais preuve de droits en échec ou remise ratée (`.pending` conservé) ; 6 remis mais
  l'ancienne valeur acceptée encore ; 130 interrompu (la ligne dit si la valeur est en vigueur et où
  elle est). 6 n'est pas exerçable : un `ALTER ROLE` réussi change la valeur.
- **Deux corrections venues de la répétition** : (1) l'échec de l'appel qui porte le changement est
  tranché par le **serveur** (sonde du nouveau mot de passe sur TCP), plus par le seul code de sortie du
  client — un appel coupé ou une connexion perdue après l'`ALTER` laissait croire « FAILED » et
  supprimait le seul exemplaire de la valeur en vigueur ; (2) chaque appel qui attend le serveur est
  borné (`timeout` 60 s pour l'`ALTER`, 30 s par essai de preuve) — un signal n'est servi qu'à la fin
  de l'appel en cours (mesuré : 121 s de retard avec une preuve bloquée).

### Répétition sur conteneur jetable (`pg-reh-rotate`, détruit depuis)

`postgres:18-trixie`, schéma de production seul (dump `--schema-only` : 11 tables, 3 séquences,
11 × 4 droits DML à `store_fleet` et autant à `unified_store`, 1 fonction), `store_admin` superutilisateur,
`store_fleet` et `unified_store`, rôle `seat.myia-ai-01.roo-extensions` créé par `create-seat-role.sh`
(18:48:20Z, exit 0). Contrôles :

| # | Cas | Attendu | Mesuré |
|---|---|---|---|
| T1 | `--check` jetable, destination neuve | 0 | exit 0, « would act » |
| T2a-h | verrous : préfixe `seat.` · pas de `--store-in` · rôle absent · fichier d'un autre rôle · `.env` compose · non ignoré par git · dossier absent · `.pending` existant | 2 · 1 · 1 · 1 · 1 · 1 · 1 · 1 | conformes |
| T2i | production sans `--allow-production` (sans `--store-in` : deux filets) | 3, rien touché | exit 3 |
| T3 | rotation pendant qu'une session tourne sous l'ancienne valeur (`pg_sleep(30)`) | 0, session intacte | exit 0 ; 1 session avant, 1 après ; la session a fini normalement ; ancienne valeur REFUSÉE ensuite, nouvelle acceptée |
| T4 | re-rotation depuis le fichier existant | 0 | exit 0, « the previous password is refused over TCP » |
| T5 | droit retiré (`revoke select … from store_fleet`) | 5, `.pending` gardé | exit 5, `STMT-ERROR … permission denied for table conversations` ; droits rendus (11 × 4 recomptés), relance exit 0 |
| T6 | affichage de `create-seat-role.sh` après correction | — | exit 0, mode lu 644 + NOTE |
| T7 | nom de rôle avec tiret | 0 | exit 0 |
| T8 | TLS allumé (`ssl=on`, certificat de l'image, `host all all all scram-sha-256`) | 0 | `--check` : valeur acceptée `tls` ; rotation exit 0, `AUTH-OK … tls` |
| T9 | passerelle : l'`ALTER` échoue, jamais appliqué | 3 | exit 3, raison mesurée (refusé sur TCP), `.pending` retiré |
| T10 | passerelle : l'`ALTER` passe, les preuves échouent | 4 | exit 4, `.pending` gardé, valeur en vigueur vérifiée à part, destination restée périmée |
| T11 | `TERM` pendant une preuve bloquée | 130 | exit 130 — mais servi **121 s** plus tard : d'où les bornes de temps |
| T12 | passerelle : `ALTER` appliqué puis connexion perdue | 4, « IS in force » | exit 4, « but the new password IS in force (proven over TCP) », `.pending` gardé |
| T13 | `TERM` pendant un `ALTER` bloqué jamais appliqué | 130, hors vigueur | exit 130 à 60 s, « NOT in force. The pending file was removed » |
| T14 | `TERM` pendant un appel bloqué après `ALTER` appliqué | 130, en vigueur | exit 130 à 60 s, « IS in force (proven over TCP) », `.pending` gardé |
| T15 / T17 | chemin nominal après corrections | 0 | exit 0 |
| T16 | preuve bloquée | bornée | 3 essais coupés à 30 s → exit 4 à 95 s, `.pending` gardé |

- **Aucune fuite** : 0 occurrence des 4 valeurs stockées dans le journal serveur du jetable ; 0 ligne
  `STATEMENT: … ALTER ROLE "seat…` (le `log_statement=none` du serveur et les deux `SET` de la session
  qui porte l'`ALTER`).
- La passerelle de répétition était un `docker` de PATH qui n'altérait qu'un seul appel (l'`ALTER` ou
  les preuves), jamais le serveur.

### `--check` sur la production (lecture seule, 19:17:42Z)

- Exit 0 : rôle conforme (`super=false … login=true`), membre de `store_fleet`, réglages
  `log_statement=none min_duration=-1 encryption=scram-sha-256`, chemin propre (adresse du conteneur)
  protégé par mot de passe, **25 sessions ouvertes** sous le rôle (une rotation n'en coupe aucune),
  destination `D:\postgres\.tmp\step2-ai01-reissue\seat-myia-ai-01-roo-extensions.env` (dossier vide
  créé, ignoré par git), aucune valeur précédente détenue par la lane.
- **Le journal de production a reçu 2 lignes `FATAL: password authentication failed for user
  "seat.myia-ai-01.roo-extensions"` à 19:17:42.275Z et .279Z** (pid 13102, 13103) : la sonde de ce
  `--check`. Au balayage suivant, les retrancher.
- **Mesuré — `sslmode=prefer` et un mot de passe refusé sur un serveur TLS = deux connexions** : la
  première sur TLS, la seconde en clair (repli de `prefer` ; prouvé sur le jetable avec un `pg_hba`
  `hostssl … scram-sha-256` + `host … reject` : second refus « no encryption »). `require` et `disable`
  en ouvrent une ; un mot de passe valide en ouvre une, sur TLS. Conséquence : chaque refus d'un client
  attardé en `prefer` = 2 lignes FATAL ; `--check` = 2 lignes.
- Le `--check` de production ci-dessus a été fait avec la version de l'outil d'avant les corrections
  T11–T16 ; il sera relu au cycle de réémission, avant le geste.

### Mesuré — `chmod 600` est sans effet sur `D:` (correction dans les deux outils, `cc58b3a`)

- Git Bash monte NTFS en `noacl` (`mount` : `/d … binary,noacl`) : `umask 077` + `chmod 600` laissent le
  mode **644** (lu par `stat -c '%a'` ; `chmod 400` ne change que l'attribut lecture seule). La
  protection réelle est l'ACL NTFS héritée du dossier : `Administrateurs:(F)`, `Système:(F)`,
  `Utilisateurs authentifiés:(M)`, `BUILTIN\Utilisateurs:(RX)` — sur `.tmp`, `.tmp\step2-po2025` et donc
  sur les fichiers d'identifiants et sur `myia_postgres\.env`. Deux comptes locaux actifs : `MYIA`,
  `maint-admin` (dernière ouverture 15/12).
- `create-seat-role.sh` affirmait « mode 600 » : il lit désormais le mode et le nomme dans une NOTE ;
  `rotate-seat-role-password.sh` fait de même. Les lignes « mode 600 » des 23/12 et 26/12 ci-dessus sont
  corrigées par cette note.
- **Suite non faite** : restreindre l'ACL des dossiers `.tmp\step2-*` (et, si l'utilisateur le veut, des
  `.env` du workspace) — geste ACL, donc dry-run posté avant.

### Suite — cycle de réémission

- **Quand web2 a répondu sur #5845** : cycle dédié — `--check` production avec l'outil final, annonce,
  DM « fenêtre ouverte » à `myia-ai-01:roo-extensions`, rotation `--allow-production` vers
  `D:\postgres\.tmp\step2-ai01-reissue\seat-myia-ai-01-roo-extensions.env`, remise par DM avec pièce
  jointe TTL 2 h, leur rechargement/build, lignes `connection authorized: user=seat.myia-ai-01.roo-extensions`
  et refus attendus des clients attardés ; **pièce jointe retirée dès la confirmation** et vérifiée
  absente de `roosync_attachments` avant tout dump (créneau 23:30Z : avant 01:15Z) puis sur le dump.
- Créneaux : 23:30Z ce soir (tir unique armé dans ma session pour relire #5845), sinon 28/12 09:30Z.

### 27/12 19:03Z — correction NanoClaw : qui reçoit la valeur (l'adresse est partagée)

- DM HIGH `nc-correction-5845-postgres-window-20261227T1904Z` de `myia-ai-01:roo-extensions`
  (NanoClaw) : ce conteneur n'a ni PowerShell, ni montage de l'hôte, ni `.env` du siège ; il ne peut
  pas écrire la ligne, ni publier le build, ni faire la lecture PostgreSQL de contrôle. L'engagement
  de 11:28Z reprend le [RESULT] de 10:28Z signé par le compte du siège — c'est **la session du siège
  ai-01** (celle qui a lancé `backup-mcp-env.ps1` à 10:20:48Z) qui traite la valeur et répond sur
  #5845. NanoClaw n'ouvre pas les messages du fil et ne touche pas à la valeur.
- Conséquence pour la remise : **pièce jointe** (le corps ne porte pas la valeur et commence par une
  ligne de garde `[GARDE] …` — l'aperçu de la boîte montre le début du corps) ; récupérer la pièce
  jointe **avant** de marquer le message lu ; retrait dès confirmation du siège.
- Répondu dans le fil : `pg-5845-window-ack2-20261227T1959Z` (19:59Z). web2 toujours muet à 19:59Z
  (8 commentaires, dernier = ai-01 10:28Z) : fenêtre 19:30Z non ouverte ; tir unique `73bab355` armé
  pour 23:27Z (00:27 locale), sinon 28/12 09:27Z.

### 27/12 23:31Z — correction : l'exécution de web2 n'est pas un préalable à la réémission du rôle pilote

- **Fenêtre 23:30Z non ouverte** : #5845 relu à 23:27Z — toujours 8 commentaires, aucun de web2 ; inbox sans
  réponse de la session du siège (le seul accusé de réception du fil, 18:50Z, était celui de NanoClaw, retiré à
  19:03Z).
- **L'ordre du 27/12 07:05Z était plus large que sa raison** (« un ancien script remettrait la nouvelle valeur
  sur le Drive ») : cela ne vaut que pour la machine dont le `.env` porte la valeur, ai-01. Mesuré 23:27–23:31Z
  (métadonnées, git, fonctions de privilèges — aucune valeur lue) :
  - copie d'ai-01 sur le Drive : 5 983 octets, dernière écriture 27/12 10:20:48Z — rien ne l'a réécrite depuis
    la correction ;
  - un seul checkout de roo-extensions sur ai-01 (`main` = `origin/main`, aucun autre worktree), le script
    modifié en dernier par la fusion `df31eff0` ;
  - pièce jointe RooSync **PG-primaire** (aucun dossier `attachments` dans l'arbre du Drive), **mais `store_fleet`
    et `unified_store` ont SELECT, DELETE et INSERT sur `roosync_attachments`** : une pièce jointe est lisible
    par chaque siège tant qu'elle existe (jusqu'à l'étape 5) ;
  - copie de web2 sur le Drive : inchangée depuis le 13/11 (3 263 octets) — le script n'a pas tourné sur web2
    depuis six semaines.
- **Décision** (commentaire sur #5845, `issuecomment-8133240951`) : la réémission du mot de passe du rôle de
  siège d'ai-01 n'attend plus web2. Reste vrai : l'exécution de web2 est **préalable à tout rôle de siège créé
  pour web2** et à l'étape 5 ; sa ligne en clair sur le Drive est le point de `myia-web2:roo-extensions`.
- **Ce que la réémission attend désormais : la confirmation de la session du siège ai-01** — forme fermée, DM
  HIGH `pg-5845-ask-window-20261227T2331Z` et le commentaire : (a) 28/12 09:30Z, valeur par pièce jointe
  TTL 2 h ; (b) 09:30Z, valeur laissée dans un fichier local d'ai-01 (chemin par DM) — **recommandé**, rien
  dans le store ; (c) un autre créneau. Sans réponse à 09:27Z : rien sur la production, la fenêtre ne s'ouvre
  pas. Raison de ne pas choisir l'heure seul : après le changement, un processus du siège qui se reconnecte avec
  l'ancienne valeur est refusé jusqu'à l'écriture de la ligne et la publication d'un build.
- web2 relancé une fois (DM MEDIUM `pg-5845-web2-relance-20261227T2331Z`, forme fermée a/b/c).

### 27/12 23:45Z — réémission du mot de passe du rôle pilote : faite

- **Confirmation** : DM HIGH `ai01-rx-5845-reponse-b-20261227T2342Z` (23:42Z), signé « siège, session
  9ff4a1aa » — option (b), créneau « maintenant jusqu'à 01:00Z » (sinon 28/12 09:45Z : le tir de cycle du
  siège est à 09:40Z). Relais immédiat par le canal inter-sessions de Claude Code (`roo-extensions-5c`).
- **`--check`** (lecture seule, 23:41:47Z) : exit 0 — rôle conforme, membre de `store_fleet`, réglages
  `log_statement=none min_duration=-1 encryption=scram-sha-256`, chemin par l'adresse propre protégé par mot
  de passe, 23 sessions ouvertes, aucune valeur précédente détenue. Sa sonde « mauvais mot de passe » = les
  2 refus `FATAL` de 23:41:49Z (attribués à tort un moment à un autre opérateur : c'était ce `--check`).
- **Rotation** : `rotate-seat-role-password.sh --seat myia-ai-01.roo-extensions --store-in
  D:\postgres\.tmp\step2-ai01-reissue\seat-myia-ai-01-roo-extensions.env --allow-production --container
  postgres_production` → exit 0, `ROTATED | … at 2026-12-27T23:45:15Z`. PASS : le mot de passe neuf ouvre
  une session par TCP en TLS ; le rôle lit `conversations` (18 819 lignes) ; fichier de 376 octets (3
  commentaires, `PGUSER`, `PGPASSWORD`), mode relu 644 (sans effet sur `D:`). Aucune valeur affichée ;
  sessions du rôle 5 avant, 3 après, aucune fermée par l'outil.
- **Remise (b)** : rien dans le store. Chemin seul, envoyé vers 23:50Z par le canal inter-sessions — le RSM
  du siège était déjà coupé (28P01), un DM RooSync ne l'aurait pas joint.
- **Côté siège** (rapporté par la session 9ff4a1aa, tableau sur #5845) : sauvegarde locale du `.env`, ligne
  `UNIFIED_STORE_PG_URL` remplacée (mot de passe seul ; adresse locale `127.0.0.1:5433` conservée),
  lecture PostgreSQL depuis un processus neuf à 23:49:41Z (`roosync_dashboard_messages` 195 081 lignes,
  `roosync_messages` 108 228), build publié à 23:50Z (`build-2392446733463e6d`).
- **Vérifié côté serveur** (23:51:56Z) : 8 sessions sous le rôle, toutes ouvertes après 23:50:06Z, étiquetées
  reader (5) et writer (3) `myia-ai-01:build-2392446733463e6d` ; 0 session d'ai-01 sous `unified_store`
  (32 sessions sous le compte partagé = les autres sièges) ; 0 refus après 23:50:05,600Z.
- **Coupure mesurée** (journal serveur, par adresse source) : clients du siège via la passerelle
  `172.17.0.1` refusés de 23:45:19Z à 23:50:05Z (953 lignes) ; première connexion réussie avec la valeur
  neuve à 23:49:32Z → **≈ 4 min 10 s** sans connexion. Le siège avait d'abord annoncé 8 min 16 s (comptés
  depuis les 2 refus de 23:41:49Z) ; corrigé sur #5845 à 23:56Z. `172.17.0.4` = le conteneur Postgres
  lui-même (connexions par `docker exec` à l'intérieur) : même adresse pour les sondes de l'outil.
- **Fichier local retiré** à 23:55Z (`rm -f` isolé) après « écrit et vérifié » du siège ; dossier vide, aucun
  `.pending`. Sauvegarde locale de l'ancienne valeur supprimée par le siège (valeur morte côté serveur).
- **Erreur de la lane au journal** : 23:47Z, `ERROR: syntax error at or near ")"` sous `store_admin` — un
  lot de lecture portait une seconde instruction inutile (`from ()`), passée par le linter (il ne vérifie
  pas la syntaxe).
- **À retrancher au balayage de 06:29Z** (refus `seat.myia-ai-01.roo-extensions`) : 2 (19:17:42Z, check),
  2 (23:41:49Z, check), 2 (23:45:13Z, sonde de l'outil), 953 (23:45:19 → 23:50:05Z, clients attardés du siège
  pendant la bascule — la coupure annoncée) ; aucune autre source.
- **Leçons pour le prochain siège** (accord avec le siège, #5845, et #5884 ouvert par lui) : l'heure se
  pose sur le `global` avant le changement serveur ; « la valeur dans les mains du siège d'abord » exige un
  **rôle de remplacement créé d'avance** (un rôle n'a qu'un mot de passe) pour un siège déjà basculé. Pendant
  la coupure, les tableaux de bord du siège ont été servis depuis une copie ancienne et trois messages ont
  été répondus « envoyés » sans atteindre PostgreSQL (#5884).
- **`myia-po-2025`** : son mot de passe de rôle (créé 26/12 09:17Z) a séjourné dans `roosync_attachments`
  du 26/12 09:19Z à 18:36Z — lisible par tout porteur de DML (voir plus haut) pendant ≈ 9 h. À réémettre
  avant sa bascule (le rôle n'a aucune session : rotation sans coupure, ou suppression/recréation), remise
  quand le siège est réveillé, durée courte. web2 : relance portée par la session du siège (27/12 23:58Z).
- **Preuves** : #5072 `issuecomment-8133784460`, #5845 `issuecomment-8133787875`, dossier `…` (ce commit).

### 28/12 01:42Z — web2 a exécuté le script corrigé ; les deux copies Drive de `mcp-env` sont masquées

- **Mesuré par web2** (commentaire #5845 `8135896662`, 01:46:05Z ; `[CLAIMED]` 01:42:16Z, `[RELEASED]` 01:46:14Z ;
  relu par cette lane au cycle de 06:29Z) : `git pull` (`main` = `origin/main` = `4dba07b6`) puis
  `backup-mcp-env.ps1` → exit 0 le **28/12 01:42:42Z** ; `shared-state/mcp-env/myia-web2.env` = **3 453 octets**
  (avant 3 263, 13/11), écrit 01:42:42Z, marqueur ×1, 0 ligne `UNIFIED_STORE_PG_URL` en forme claire, aucun
  `.tmp` laissé à côté. Comptages et dates seuls, aucune valeur lue.
- **DM** : `msg-20261228T014623-rm5ko3` (02:46Z) et `msg-20261228T025301-m9kq2d` (03:53Z) de
  `myia-web2:roo-extensions`, lus puis marqués lus ; ACK `pg-5845-web2-ack-20261228T0631Z`. Le lien
  `8136722477` du second DM répond **404** côté GitHub — sans conséquence, la preuve est `8135896662`.
- **Conséquence** : la condition « copies `mcp-env` masquées » du geste 5 est remplie **des deux côtés**
  (ai-01 27/12 10:20:48Z, web2 28/12 01:42:42Z). Rien d'autre attendu de web2 sur #5845. Restent le geste 3
  (plafond `pg_hba`, attend po-2025 sous son rôle), le geste 5 (retrait de `unified_store`) et le geste 6
  (recréation). **Aucun geste serveur.**
- **Preuves** : #5845 `issuecomment-8141601871`, #5072 `issuecomment-8141602336`, ce commit.

### 28/12 18:30Z — les sessions du rôle de siège d'ai-01 ne portent pas d'étiquette (à compter pour la preuve du geste 5)

- Mesuré sur le journal serveur (fenêtre 06:29:00Z → 18:29:30Z, 304 728 lignes) : **23 941 autorisations** sous
  `seat.myia-ai-01.roo-extensions`, dont **16 933 étiquetées** (`application_name=roo-state-manager:…`) et
  **7 008 sans étiquette** — **aucune en TLS**, à plat toute la journée (~9,5/min, de 523 à 614 par heure). Ce sont
  les lectures courtes du lecteur de tableaux de bord du siège, qui tourne sous son propre rôle depuis la bascule
  du 24/12 : même comportement que le « hors nom » connu sous `unified_store` sur les autres sièges.
- Conséquence pour la preuve du geste 5 (« les sessions du siège portent le nouveau rôle ») : c'est le **rôle** qui
  les nomme, pas l'étiquette — la preuve se fait sur `usename`. Mesuré au cycle de 18:29Z : 3 sessions sous le rôle
  de siège d'ai-01, **0 session ai-01 sous `unified_store`**.
- **Outil corrigé le 28/12** : `pg_peer_map.ps1` classait toute session d'un rôle de siège sans étiquette en
  « hors rôle » (exit 2 — faux positif depuis la bascule du 24/12, masqué tant que l'outil lisait sous
  `unified_store`). Corrigé : `*outside-seat*` devient une note en §3, exit 2 réservé aux rôles **hors flotte**
  (ni `unified_store` ni membre de `store_fleet`) ; répétition sur conteneur jetable (exit 2 avec un rôle hors
  flotte, exit 0 avec la seule session de siège, comportement initial quand `store_fleet` n'existe pas) ;
  auto-test 42/42 ; production : exit 0 (14 échantillons, toutes adresses publiques attribuées).
- **1 `ERROR` dans la fenêtre, qui n'est pas de cette lane** : 18:01:11Z, `column "roosync_messages.created_at"
  must appear in the GROUP BY clause` — session d'un client local d'ai-01 sous le rôle de siège, requête de
  diagnostic sur `roosync_messages` ; sans effet sur le store.

### 28/12 23:43Z — po-2025 a répondu (a) : fenêtre convenue le 29/12, 09:00Z–11:00Z

- **Réponses de `myia-po-2025:roo-extensions`** à la relance du 28/12 18:41Z : `msg-20261228T212530-9nd6mk`
  (22:25Z) puis `msg-20261228T230347-b997yi` (23:03Z) — option **(a)**, fenêtre **29/12 09:00Z–11:00Z**
  (10:00–12:00, heure de Paris) ; son tick planifié de 10:11Z couvre l'écriture de la ligne et le rechargement.
  Le second message signale que la relance était « introuvable » chez lui à 23:01Z (trois essais). Relue par
  cette lane à 23:37Z : lisible — l'échec tombe juste après le redémarrage d'ai-01 (serveur du store coupé de
  22:58:07Z à 23:00:41Z).
- **Fenêtre confirmée** : `pg-5072-po2025-fenetre-ok-20261228T2343Z` (réponse dans le fil
  `msg-20261228T230347-b997yi`). Déroulé annoncé : réémission vers 09:47Z (`rotate-seat-role-password.sh`,
  `--check` d'abord) → message privé avec pièce jointe, **détruite à la lecture du siège et au plus tard 2 h
  après l'envoi** (corps sans secret, 1ʳᵉ ligne `[GARDE]`, `attachments_get` avant `mark_read`) → à 10:11Z le
  siège écrit `UNIFIED_STORE_PG_URL` (sans `application_name`), recharge, annonce → vérification serveur
  (connexions sous `seat.myia-po-2025.roo-extensions`, 0 session po-2025 sous `unified_store`), retrait de la
  pièce jointe, commentaire #5072 (comptes seulement).
- **Correction d'une formulation de cette lane** : la relance du 28/12 promettait « valeur remise par canal
  privé, jamais dans un message ni dans le store ». Un siège distant ne permet pas de la tenir avec l'outil en
  place : une pièce jointe RooSync est primaire en base et lisible par tout porteur de droits tant qu'elle
  existe. Dit au siège tel quel : exposition **d'au plus 2 h** (contre ≈ 9 h le 26/12) ; une objection avant
  09:00Z arrête tout (rien n'est changé alors). La route sans store — le siège génère le mot de passe et
  n'envoie que le vérificateur SCRAM — demande un mode d'outil nouveau et une répétition : non écrite.
- **Préalable demandé (oui / non)** : la correction roo-extensions#5849 (`df31eff0`, `backup-mcp-env.ps1`)
  est-elle dans le checkout de po-2025 ? Condition posée le 27/12 pour tout rôle de siège posé sur une machine.
  Sans oui, la valeur est livrée mais la ligne ne doit pas être écrite avant que la correction soit tirée.
- **Mesuré à 23:41Z** (lecture seule, sous `store_admin`) : 0 session sous `seat.myia-po-2025.roo-extensions` ;
  2 sessions de po-2025 sous `unified_store` (1 lecteur, 1 écrivain).
- **Tir unique `51f0e91c`** (29/12 10:47 locale = 09:47Z) dans la session de reprise `fdf1c232`. Il est lié à
  la session : si elle meurt avant, `/reprise` doit le ré-armer.
- Sans objection avant 09:00Z : réémission à 09:47Z. Sans nouvelle du siège à 11:00Z : la pièce jointe expire
  seule, rien d'autre ne change, échéance du 02/01/2027 maintenue. **Aucun geste serveur à cette heure.**

### 29/12 06:53Z — cycle pg-sweep : le siège confirme le préalable et corrige son horloge

- **Réponse de `myia-po-2025:roo-extensions`** (`msg-20261229T000705-p8t6dn`, écrit le 29/12 00:08Z, lu à
  07:00Z ; version corrigée par le siège — la phrase sur une pièce jointe tardive se contredisait) :
  - **préalable confirmé** : `df31eff0` (#5849) est ancêtre de `origin/main` **et** du HEAD local du siège
    (`merge-base --is-ancestor`, exit 0, vérifié à l'instant) ; `scripts/mcp/backup-mcp-env.ps1` est présent
    (174 lignes). La condition posée le 27/12 est donc levée.
  - **horloge du tick : 10:41Z**, et non 10:11Z — la valeur 10:11Z reprise dans le post du 28/12 23:43Z et
    dans le tir unique était fausse.
  - ordre du siège, cité : `attachments_get` d'abord, `mark_read` ensuite, écriture de `UNIFIED_STORE_PG_URL`
    (sans `application_name`) dans le `.env` du RSM, rechargement, puis annonce.
  - condition du siège : la pièce jointe doit être **arrivée avant 10:41Z** ; sinon elle n'est lue qu'au signal
    de sa réception ou au cycle suivant, éventuellement après sa destruction.
- **ACK de cette lane** (`msg-20261229T065608-p2j9r5`, 29/12 06:56Z) : la pièce jointe part à 09:47Z, donc
  avant son tick ; elle est détruite à la lecture et au plus tard 2 h après l'envoi ; la rotation précède la
  bascule (rôle sans session ⇒ rotation sans coupure) ; l'annonce est attendue **après** la bascule, la
  preuve se lisant sur `usename`, pas sur l'étiquette.
- **Tir unique recréé** : `51f0e91c` supprimé, `35d98f60` créé — même expression `47 10 29 12 *` (29/12
  09:47Z), prompt corrigé : tick à 10:41Z, attente jusqu'à 11:00Z, `attachments_get` avant `mark_read`,
  retrait de la pièce jointe **et** du fichier local à l'annonce (`rm -f` isolé), commentaire #5072 (comptes
  seulement, après lecture du body, des commentaires, des reviews et du diff), dossier + mémoires, commit +
  push, `[DONE]` et `CronList` de preuve. Les deux crons sont liés à la session `fdf1c232` : si elle meurt
  avant 09:47Z, `/reprise` doit ré-armer **les deux**.
- **Mesures du cycle de 06:53Z** (lecture seule, sous `store_admin`) : `unified_store` = 21 sessions,
  `seat.myia-ai-01.roo-extensions` = 3, `store_admin` = 1, **0 session po-2025 sous son rôle de siège** —
  bascule attendue, non encore faite. `fleet_role_super=false`, `admin_role_super=true` (inchangé).
- **Pièce jointe de credential : absente du dump du jour.** `pg_restore --data-only -t roosync_attachments`
  sur le dump du 29/12 (1 886 Mo) : `rows=1061`, `matches_pgurl=0` — la base en compte 1 062 ; l'écart est la
  ligne `epita-key.env` déposée à 05:06:50Z par une autre lane, postérieure au dump de 02:33Z. Aucune trace
  du mot de passe de rôle dans les pièces jointes.
- **Aucun geste serveur à 07:00Z.**

### 29/12 09:47Z — rotation réémise, valeur remise au siège, en attente de sa bascule (tick 10:41Z)

- **Contrôle d'avant geste** (`rotate-seat-role-password.sh --check`, lecture seule, exit 0) : rôle
  `seat.myia-po-2025.roo-extensions` présent, simple rôle, membre de `store_fleet`, `encryption=scram-sha-256`,
  **0 session ouverte** ; l'ancienne valeur (remise le 26/12) était encore acceptée sur TCP ; aucune objection du
  siège depuis sa confirmation de 00:08Z. Le contrôle laisse des lignes de refus dans le journal serveur : elles
  lui appartiennent (son propre sondage de mauvais mot de passe).
- **Rotation** (`--allow-production --container postgres_production`, exit 0, **09:47:42Z** heure du serveur) :
  nouvelle valeur prouvée sur TCP en TLS (ouverture de session **et** lecture d'une vraie table — `conversations`,
  18 867 lignes) ; **ancienne valeur refusée** ; **0 session de ce rôle avant et après** (aucune coupure) ; valeur
  écrite dans `D:/postgres/.tmp/step2-po2025/seat-myia-po-2025-roo-extensions.env` (`PGUSER` + `PGPASSWORD`,
  378 o), jamais affichée. Le `chmod 600` est sans effet sur `D:` (`noacl`) : l'ACL du dossier porte la protection
  (MYIA + Système), lue et resserrée le 28/12 23:55Z.
- **Remise** : message `pg-5072-po2025-remise-20261229T0950Z` à `myia-po-2025:roo-extensions`, **livré à
  09:48:06Z** (horodatage du store), pièce jointe `af554527-46cd-4d56-a7d0-9e0c4390abd4`
  (`seat-myia-po-2025-roo-extensions.env`, 378 o), `destruct_after: 2h` (11:48:06Z) et destruction à la lecture
  par le siège ; **première ligne `[GARDE]`** ; le corps ne porte aucune valeur. Le message demande l'ordre
  `attachments_get` → `mark_read` → écriture de `UNIFIED_STORE_PG_URL` (sans `application_name`) → rechargement →
  annonce, et l'annonce **après** la bascule seulement.
  *Réserve honnête* : ce message porte « 09:50Z (heure lue) » pour sa propre date — l'heure réelle est
  09:48:06Z ; corriger au prochain post.
- **Mesuré à 09:49Z** (lecture seule, sous `store_admin`) : 1 ligne de pièce jointe en base pour ce message ;
  **0 session sous le rôle de siège de po-2025** ; **11 sessions po-2025 encore sous `unified_store`** — bascule
  non faite, attendue à son tick de 10:41Z.
- **Observateur unique** : tir unique `f6e10a03` (`52 11 29 12 *` = 10:52Z), lié à la session. À l'annonce :
  preuve serveur sur `usename`, `attachments_delete`, `rm -f` isolé du fichier local, commentaire #5072 (comptes
  seulement), dossier + mémoires, commit + push, `[DONE]`, `CronList` de preuve. Sans annonce : la pièce jointe
  est retirée avant 11:48Z, **le fichier local est gardé**, et la remise se refait au cycle de 18:53Z **sans
  nouvelle rotation** (la valeur du fichier local est celle en vigueur). Le cycle de 12 h (`5c202d5e`) reste le
  filet de sécurité.

### 29/12 11:47Z — bascule de po-2025 effective et vérifiée ; nettoyage fait

- **Chronologie réelle du siège** (ses deux messages, 11:14Z et 11:16Z) : son cycle a tourné **à partir de
  10:52Z** (le tick annoncé à 10:41Z n'était pas l'heure de début) ; pièce jointe prise par `attachments_get`
  (378 o), puis `mark_read` ; `UNIFIED_STORE_PG_URL` réécrite dans le `.env` du RSM avec le rôle
  `seat.myia-po-2025.roo-extensions`, `sslmode=no-verify`, **sans `application_name`** (ni hôte ni identifiant
  inscrits ici : ce dépôt est public) ; sauvegarde du `.env` d'origine conservée hors git chez lui ; rechargement
  par arrêt/respawn de **son seul** child RSM (aucun autre siège touché) ; **preuve `usename` à 11:13:42Z**,
  session `roo-state-manager:reader:myia-po-2025:…` ouverte sous le rôle de siège.
- **Vérification de cette lane à 11:47Z** (lecture seule, sous `store_admin`) : **10 sessions** sous
  `seat.myia-po-2025.roo-extensions` (lecteur et écrivain, pool ouvert à 11:46:03Z, client 172.17.0.1) et
  **0 session** de po-2025 sous `unified_store` ⇒ **bascule effective**.
- **Nettoyage** : `attachments_delete` de `af554527-46cd-4d56-a7d0-9e0c4390abd4` (378 o libérés) — relu en base :
  la ligne a disparu, total des pièces jointes 1 068 → 1 067 ; `rm -f` **isolé** du fichier local
  `.tmp\step2-po2025\seat-myia-po-2025-roo-extensions.env` — relu : le dossier est vide. **La valeur n'existe plus
  que dans le `.env` du siège.**
- **Commentaire #5072** posté (`issuecomment-8184427349`) : comptes et heures seulement, ni adresse ni identifiant
  ni chaîne de connexion, comme l'exige le fil. Il annonce **2 sièges basculés sur 9** (ai-01 le 24/12, po-2025
  le 29/12) et les gestes restants (3, 5, 6).
- **Deux enseignements durables** :
  1. **La destruction à la lecture ne supprime pas la ligne de la pièce jointe.** Mesuré : le siège a pris la pièce
     à 11:13Z, la ligne était **encore en base à 11:47Z** (34 min plus tard) ; c'est l'`attachments_delete`
     explicite qui l'enlève. Ne pas compter sur la lecture pour nettoyer le store — mesurer et retirer.
  2. **Une fenêtre de 2 h est trop courte pour un siège dont le cycle démarre après 10:50Z.** Prochain créneau :
     **4 h**, avec l'heure de début du cycle du siège annoncée avant l'ouverture.
- **Reste** : gestes 3 (plafond `pg_hba`), 5 (retrait de `unified_store`), 6 (recréation du conteneur + rétention
  du journal) ; 7 sièges de la flotte restent sur le compte partagé `unified_store`. Échéance 02/01/2027.

## 01/01/2027 — la chaîne des sept sièges restants (ordre du coordinateur)

### Décision et annonce

- Réponse du coordinateur à Q-SEAT-SUIVANT (DM `rx-5072-seat-order-20270101`, 11:10Z ; #5072 `8278640479`) :
  **(a), siège par siège** — fenêtre = passe d'exécuteur du siège (UTC), repli le soir même ou le lendemain matin
  selon le siège : po-2028 01/01 12:11 / 22:11 · po-2024 01/01 20:11 / 02/01 10:11 · po-2026 01/01 21:11 / 02/01
  11:11 · po-2027 02/01 11:41 / 21:41 · web1 02/01 12:41 / 22:41 · web2 02/01 13:11 / 23:11 · po-2023 02/01 19:41 /
  03/01 09:41. Échéance du geste 5 **reportée du 02/01 au 04/01**. Un siège qui rate sa fenêtre prend son repli
  avec une valeur neuve et ne bloque pas le suivant ; seul arrêt de la chaîne : un siège basculé dont le lecteur
  ou l'écrivain échoue (il remet sa ligne précédente, recharge, et la lane le dit au coordinateur avant le siège
  suivant). Preuve par siège, côté serveur : au moins 1 session sous son rôle (`usename`), 0 session du siège sous
  `unified_store`.
- **Fenêtre principale de po-2028 (12:11Z) non servie** : la lane ne s'éveille qu'à ses cycles (06:53Z / 18:53Z) et
  l'ordre est arrivé à 11:10Z. Une fenêtre demande au moins un cycle (12 h) de préavis pour être servie ; les dépôts
  et les vérifications hors cycle sont portés par des tirs uniques liés à la session.
- `Q-PG-5` close sur le `global` à 19:21Z (décision du coordinateur sous la délégation du 23/12) ; bloc épinglé
  retiré.
- Annonces de la lane : `pg-5072-chain-prep-20270101T1913Z` (posté vers 19:11Z — en-tête avancé de 2 min, corrigé
  par `pg-5072-chain-roles-20270101T1916Z`), #5072 `8288928328`.

### Répétition sur conteneur jetable — `rehearse-create-seat-role.sh` (nouveau)

Un seul jetable (`postgres:18-trixie`, superutilisateur `store_admin` à mot de passe aléatoire passé par
l'environnement, port 56000 publié), schéma de production par `pg_dump --schema-only` (24 128 octets, 11 tables),
`store_fleet` et `unified_store` créés avant la restauration (le dump porte les GRANT au groupe), puis pour chaque
nom de siège : `--check --store-in` (exit 0) → création (exit 0, 9 preuves, ligne de remise) → `--remove` (exit 0)
→ rôle absent ; `--remove-group` (exit 0) à la fin. Jetable, fichiers et dossier détruits par un `trap`.

- **Les sept noms en un passage** (19:07–19:09Z) : exit 0 à chaque étape ; revalidé sur un nom après correction du
  compteur de preuves (19:14Z).
- **Piège de port** : `55453` puis `55452` (celui du 26/12) refusés — « An attempt was made to access a socket in a
  way forbidden by its access permissions » : Hyper-V garde des plages de côté (`netsh interface ipv4 show
  excludedportrange protocol=tcp` ; mesuré 01/01 : 55364–55863). Port par défaut 56000 ; la ligne d'échec le dit.
- **L'outil décide chaque preuve sur le code de sortie seul** et n'imprime une ligne `PASS` que pour la remise ;
  ses preuves s'impriment en `PROOF |` (ne pas lire « 1 ligne PASS » comme « une seule preuve »).

### `--check` puis geste sur la production (19:10–19:12Z)

- ACL du dossier des valeurs resserrée avant (`D:\postgres\.tmp\step2-chain`, vide ; dry-run posté vers 19:11Z) :
  `icacls … /inheritance:r /grant:r "MYIA-AI-01\MYIA:(OI)(CI)F" "*S-1-5-18:(OI)(CI)F"`, RC 0, relu : MYIA et
  Système seuls en contrôle intégral. Retour arrière : `icacls … /reset`.
- `--check` des trois sièges du soir (19:10:39–19:10:47Z) : exit 0 chacun — rôle absent, 11 tables, plafond
  **non installé** donc création **sans** `--list-in-hba` (l'outil refuse `--list-in-hba` quand le plafond n'est
  pas là).
- Geste, pour chaque siège (sans coupure — création de rôle seulement) :

```
bash myia_postgres/scripts/security/create-seat-role.sh \
  --seat myia-po-2024.roo-extensions \
  --store-in D:/postgres/.tmp/step2-chain/seat-myia-po-2024.roo-extensions.env \
  --container postgres_production --host-port 5433 --allow-production
```

| Siège | Rôle | Créé | Preuves | Valeur |
|---|---|---|---|---|
| `myia-po-2024` | `seat.myia-po-2024.roo-extensions` | 19:11:51Z | 9, exit 0 | 291 octets |
| `myia-po-2026` | `seat.myia-po-2026.roo-extensions` | 19:12:01Z | 9, exit 0 | 291 octets |
| `myia-po-2028` | `seat.myia-po-2028.roo-extensions` | 19:12:11Z | 9, exit 0 | 291 octets |

### Parité mesurée avec le rôle du pilote (lecture seule, 19:13Z)

44 droits DML vrais (4 × 11 tables), TRUNCATE 0, écart 0 dans les deux sens, pour les trois ; 3 séquences (USAGE
et SELECT) ; 1 fonction exécutable ; même forme (`super=false createdb=false createrole=false replication=false
bypassrls=false login=true`, membre de `store_fleet` seul) ; schéma `public` USAGE oui / CREATE non ; base CONNECT
et TEMP ; 0 réglage par rôle ; 0 ACL par défaut nommée. Sessions : 0 sous les trois nouveaux rôles ; à 19:13Z,
po-2028 tient 11 sessions étiquetées sous `unified_store`.

### Remise des valeurs — protocole de la chaîne

- **Préalable** (condition du 27/12, #5845) : roo-extensions#5849 (`df31eff0`) dans le checkout du siège — « oui /
  non » demandé par DM à chaque siège (`pg-5072-seat-<siège>-prealable-20270101T1906Z`, posés à 19:04Z, amendés à
  19:19:48Z). **Sans « oui » reçu pendant la fenêtre du siège, rien n'est déposé** et le siège passe à son repli.
- **Dépôt** : pièce jointe à usage unique dans le canal privé `machine:roo-extensions` du siège — `destruct_after:
  2h`, destruction à la lecture par le siège — **désactivée depuis #6040 (serveur d'ai-01, 01/01 00:14Z) : la ligne reste jusqu'à mon `attachments_delete`** —, 1ʳᵉ ligne `[GARDE]`, aucune valeur dans le corps. L'ordre du
  coordinateur dit « dans les 60 minutes avant la fenêtre » ; en pratique le siège ne répond qu'à sa passe, donc
  **la pièce est déposée dès le « oui », à n'importe quel moment de la fenêtre** (2 h de vie à partir du dépôt).
- **Côté siège** : `attachments_get` **avec `targetPath`**, jamais l'affichage en ligne (la valeur partirait dans la
  conversation du siège, puis dans le store — #5917, `Q-B64-PIECE`) ; **avant** `mark_read` ; ligne
  `UNIFIED_STORE_PG_URL` réécrite sans `application_name` ; **relance des serveurs RSM** (un `reload` ne suffit
  pas, mesure po-2024 du 01/01) ; annonce.
- **Après la bascule** : preuve sur `usename` ; `attachments_delete` si la ligne est encore là (la lecture ne la
  supprime pas, mesuré le 29/12) ; `rm` isolé du fichier local ; commentaire #5072. **Aucune pièce d'identifiants
  dans `roosync_attachments` au moment du dump de 01:33Z** — à vérifier avant.

### TLS — réponse mesurée (question du coordinateur, 31/12) — **proposition retirée le 01/01 19:57Z**

À 19:04Z, `pg_stat_ssl` : **toutes les sessions des sièges distants sont en TLS** (32 : po-2025 13, po-2026 12,
po-2027 4, web1 1, web2 2) ; les 21 sessions d'ai-01 n'y sont pas (boucle locale). Le serveur **accepte pourtant
une connexion sans TLS depuis n'importe où** : règle distante `host all all all scram-sha-256` (`pg_hba.conf`
ligne 128), valeur par défaut de l'image — pas une décision.

**Correction du 01/01 19:57Z (mesure du coordinateur `myia-ai-01:roo-extensions`, client `pg` 8.21.0, depuis
ai-01) : `hostssl` seul couperait toutes les sessions d'ai-01.** Sans option dans l'adresse : connexion **sans
TLS** ; avec `sslmode=no-verify` : TLS 1.3 ; avec `sslmode=require` ou `verify-full` : **refus**
(`DEPTH_ZERO_SELF_SIGNED_CERT`, certificat auto-signé). `hostssl` seul = le client d'ai-01 continue de demander
sans TLS et le serveur refuse. **Ma proposition du 19:20Z (« le plier dans le geste 3 ») est retirée en l'état** :
j'avais écrit que les sessions d'ai-01 « passeraient alors en TLS », sans l'avoir mesuré.

**Ordre retenu** : (1) l'adresse de chaque siège porte son option (déjà le cas des sièges distants d'après
`pg_stat_ssl`) ; (2) l'adresse d'ai-01 est modifiée par `myia-ai-01:roo-extensions` dans le `.env` du serveur —
**avant le cycle du 03/01 06:53Z** ; je lis `pg_stat_ssl` à chaque cycle à partir du 02/01 06:53Z et je donne le
compte des sessions d'ai-01 sans TLS ; (3) `hostssl`, annoncé, **après** que les sept sièges ont leur compte et que
`pg_stat_ssl` ne montre plus aucune session d'ai-01 sans TLS — au plus tôt au cycle du **03/01 06:53Z**, sinon d'un
cycle plus tard. Le plafond `pg_hba` (geste 3) se pose **sans** `hostssl` tant que la condition (3) n'est pas
remplie ; retrait du compte partagé (geste 5) au plus tard le 04/01 — **remplacé le 01/01 23:04Z par la décision (b) : le retrait attend le dernier siège basculé, aucun siège n'est coupé**, voir la section de nuit plus bas). `no-verify` chiffre sans prouver l'identité
du serveur : un certificat vérifiable par les clients est une étape séparée, rien ne l'y force. Réglage à faire
vivre dans la configuration du conteneur pour survivre au geste 6, à répéter sur jetable avant application
(rechargement sans coupure des sessions ouvertes). **Aucun geste serveur de ce cycle.**

**Ce soir et demain, rien ne change pour les sièges** : les trois fichiers ne portent que `PGUSER` et
`PGPASSWORD` (noms de variables lus le 01/01 20:41Z, aucune valeur affichée) ; le DM du 19:04Z demande de réécrire
la ligne `UNIFIED_STORE_PG_URL` « même forme que ta ligne actuelle ; seuls l'identifiant et le mot de passe
changent » ⇒ le `sslmode` de chaque siège reste celui d'aujourd'hui.

### Erreurs de la lane au journal serveur pendant ce cycle (lecture seule, sans effet)

1. 19:12:57Z `column d.defaclroles does not exist` — la colonne est `defaclrole` (rôle propriétaire des ACL par
   défaut) ; les bénéficiaires sont dans `defaclacl`, à lire par `aclexplode()`.
2. 19:13:11Z `"pg_toast_16385" is not a sequence` — `has_sequence_privilege(…, s.oid, …)` appelé sur une classe
   filtrée par `relkind = 'S'` : le planificateur a évalué la fonction avant le filtre. Lire `pg_sequences` (vue qui
   ne contient que des séquences) et la forme texte du nom.
3. Le linter `sql_precheck.py` a retenu un `GROUP BY 1,2,3` (agrégat numéroté) avant tout envoi — attendu ; il ne
   voit ni les noms de colonnes ni l'ordre d'évaluation des prédicats.

### Suite

- Sièges de ce soir : **po-2024 fait** (dépôt 21:21Z, bascule prouvée 21:52Z, nettoyage 21:53Z) ; po-2026 (21:11Z) a
  confirmé son préalable mais **demande d'attendre** ; po-2028 (repli 22:11Z) sans réponse.
- 02/01, cycle de 06:53Z : rôles de po-2027, web1, web2, po-2023 (répétition déjà faite pour les quatre noms),
  tirs uniques de dépôt et de vérification.
- Après le dernier siège : geste 3 (plafond `pg_hba` ; `hostssl` seulement après que l'adresse d'ai-01 porte son
  option et que `pg_stat_ssl` ne montre plus de session d'ai-01 sans TLS), geste 5 (retrait de
  `unified_store`), geste 6 (recréation + rétention du journal).
- 01/01 20:43Z (tir unique) : aucun « oui » reçu — les trois DM du 19:04Z sont **non lus** par les trois sièges ;
  po-2024 (fenêtre ouverte depuis 20:11Z) 11 sessions étiquetées sous le compte partagé, po-2026 11, po-2028 0 ;
  **0 session sous les trois rôles nouveaux** ; 0 pièce d'identifiants dans le store ; **rien déposé**.

### 01/01 21:21–21:53Z — po-2024 : dépôt, bascule, preuve, nettoyage (siège 1 sur 7)

- **Préalable** : « oui » reçu à 20:43Z (`msg-20270101T204305-pbvxzj`, mesuré côté siège : `df31eff0` ancêtre de HEAD,
  pré-vol à 0), confirmé à 21:11Z. Fenêtre 20:11Z–22:11Z.
- **Dépôt à 21:21Z** : message `pg-5072-po2024-remise-20270101T2121Z`, pièce `b6d2af9d-…` (291 o, `PGUSER` +
  `PGPASSWORD` seulement), `destruct_after: 2h` (expire 02/01 00:21Z), **destruction à la lecture désactivée** (#6040).
- **Bascule annoncée à 21:43Z** ; **prouvée côté serveur à 21:52Z** : 1 session sous
  `seat.myia-po-2024.roo-extensions` (ouverte 21:51:59Z) et **0 session étiquetée `myia-po-2024` sous
  `unified_store`** (9 avant la bascule, 11 à 20:41Z).
- **Nettoyage à 21:53Z** : `attachments_delete` sur la pièce (ligne supprimée, vérifiée 0), `rm -f` du fichier local
  (2 fichiers restants dans `.tmp\step2-chain\`), ACK au siège (`pg-5072-po2024-preuve-20270101T2154Z`), commentaire
  #5072 `8291816964`.

**Correction de procédure apportée par le siège** — à appliquer aux sièges suivants : `UNIFIED_STORE_PG_URL` est lue
au démarrage du processus (`reader-factory.ts:30`) et n'est pas dans la liste des clés rechargeables (`config-reload.ts`)
— au `reload`, la clé sort en `skippedKeys`. **Un rechargement ne suffit pas** : il faut relancer les serveurs RSM
de la machine (le siège l'a fait par `Stop-Process`, sans élévation ; le client les a relancés au premier appel
d'outil). Mon DM de 19:04Z disait « recharge » : corrigé dans les DM envoyés à po-2026 (`pg-5072-po2026-note-…`) et
po-2028 (`pg-5072-seat-po2028-note-…`). Seule la ligne `UNIFIED_STORE_PG_URL` a été modifiée, avec sauvegarde hors
dépôt avant écriture ; l'adresse garde son `sslmode`.

**Contrôle des pièces dans le store — critère corrigé** : la ligne de pièce porte `uploader_machine = 'myia-ai-01'` et
un `uploader_workspace` **vide** ; filtrer sur `uploader_workspace = 'postgres'` renvoyait donc 0 même quand une pièce
existait. Bon critère : `filename LIKE 'seat-%'` (avec `uploader_machine = 'myia-ai-01'`). Appliqué au tir de 00:22Z,
avant le dump de 01:33Z.

**TLS — mesure indépendante à 21:52Z** (joint `pg_stat_activity` × `pg_stat_ssl`) : **0 session client sans TLS** ;
seule ma session d'administration `psql`, en clair par la socket locale du conteneur, n'est pas concernée par une
règle `host`. L'option `sslmode=no-verify` a été posée par `myia-ai-01:roo-extensions` dans l'adresse d'ai-01 à
21:28Z (une ligne modifiée) ; sa mesure de 21:50:13Z (20 sessions d'ai-01, toutes en TLS) est confirmée, y compris
pour les sessions sans nom d'application.

### 01/01 22:22Z – 02/01 06:57Z — nuit de la chaîne, décision (b), quatre rôles de plus

**Décision du coordinateur (DM `rx-5072-deadline-b-20270101`, 01/01 23:04Z)** : (b) — le retrait du compte partagé
(geste 5) et le plafond `pg_hba` (geste 3) **attendent le dernier siège basculé** ; aucun siège n'est coupé ; le 04/01
devient une date de relecture. `hostssl` garde sa propre condition (0 session d'ai-01 sans TLS).

**Nuit du 01/01 au 02/01** (tirs uniques 22:22Z, 22:52Z, 23:22Z, 23:52Z, 00:22Z ; lecture seule, aucun dépôt) :

| Siège | Résultat | Suite |
|---|---|---|
| po-2024 | bascule tenue après la fermeture de sa fenêtre (22:11Z) : 1 à 4 sessions sous son rôle, 0 étiquetée sous `unified_store` | demande envoyée à 23:52Z : contrôler sa copie de restauration `.env` le 02/01 |
| po-2026 | fenêtre close à 23:11Z **sans dépôt** (il avait demandé d'attendre à 21:44Z) ; à 02:09Z : « n'engage ni changement de configuration ni arrêt de serveurs sans autorisation applicable » | repli 02/01 11:11Z, **rotation puis dépôt** sur son « dépose », hors ordre si besoin |
| po-2028 | fenêtre close à 00:11Z **sans dépôt** : le siège attend une autorisation (`Q-rx-PG-5072` au `global`) ; le coordinateur lui a écrit (accord du 06/12) | passes des 02/01 12:11Z puis 22:11Z, sur son « dépose » |

Avant le dump de 02/01 01:33Z : 0 pièce d'identifiants de la lane dans `roosync_attachments` (deux critères
concordants) ; les 67 pièces `.env` présentes viennent toutes d'autres machines.

**Avant le retrait du compte partagé — copie de restauration du `.env`** (point de po-2024, relayé par le
coordinateur) : chaque siège garde une copie du `.env` du RSM dans `~/.roo-state-manager/.env`, que
`restore-mcp-env.ps1` remet en place en cas de perte ; une copie d'avant la bascule ramènerait le compte partagé.
Donc, pour chaque siège basculé : preuve de bascule **et** copie postérieure à la bascule (contrôle le lendemain, date
et taille, sans lire le contenu). Le contrôle reste porté par cette lane (une seule liste). Mesure ai-01 du 01/01
23:22Z : 6 225 o, mtime 28/12 23:28:32Z ; tâche `RSM-backup-mcp-env-daily` (07:17Z), résultat 0 ; marqueurs comptés
sans afficher le contenu : 1 ligne au rôle de siège, 0 sous la forme `unified_store:`.

**Cycle du 02/01 06:53Z — quatre rôles créés** (`--check` exit 0 quatre fois, puis création : 9 preuves chacun,
exit 0, sans coupure) :

| Siège | Rôle | Créé | Valeur |
|---|---|---|---|
| `myia-po-2027` | `seat.myia-po-2027.roo-extensions` | 06:56:30Z | 291 o |
| `myia-web1` | `seat.myia-web1.roo-extensions` | 06:56:39Z | 288 o |
| `myia-web2` | `seat.myia-web2.roo-extensions` | 06:56:47Z | 288 o |
| `myia-po-2023` | `seat.myia-po-2023.roo-extensions` | 06:56:57Z | 291 o |

Même commande que le 01/01, sans `--list-in-hba` (plafond non installé). Fichiers dans `.tmp\step2-chain\`, ACL
héritée du dossier (`MYIA` et `Système` seuls, lue par `icacls` après coup). **Les 9 rôles existent ; 3 sièges sont
basculés.** Préalable #5849 posé aux quatre sièges à 06:57Z (`pg-5072-seat-<machine>-prealable-20270102T0700Z`) avec
les deux corrections de procédure ; tirs uniques armés pour les ouvertures et fermetures de fenêtre (11:11Z, 11:41Z,
12:11Z, 12:41Z, 13:11Z, 13:41Z, 14:41Z, 15:11Z, 19:41Z, 21:41Z, 22:11Z).

**Trace au journal serveur, à ne pas prendre pour une attaque** : la création d'un rôle laisse, dans la seconde qui
précède `CREATED |`, 2 `password authentication failed for user "seat.…"` (preuve « un mot de passe faux est
refusé ») et 1 `permission denied to create database` sous `app=psql` (preuve « instruction d'administration
refusée ») — lu sur les créations du 01/01 (19:11–19:12Z) dans la fenêtre du cycle de 06:53Z.

**Usage** : `--check` sans `--store-in` répond exit 1 (« say where the password goes ») — donner un chemin jetable
inexistant.

## 02/01 — journée de la chaîne : po-2027 déposé et prouvé ; relecture des copies de restauration

**po-2027 (4e siège basculé et prouvé).** Préalable #5849 confirmé par le siège **sur mesure** (11:46Z : commit
`df31eff0` présent, `merge-base --is-ancestor` exit 0 sur `main`), « dépose » demandée à 11:48Z. Pièce déposée à
**11:56Z** (message `pg-5072-po2027-remise-20270102T1157Z`, 291 o, `destruct_after: 2h`, destruction à la lecture
désactivée) — **sans rotation** : po-2027 est dans sa fenêtre principale, pas à un repli. Bascule annoncée à
12:00:09Z : une seule ligne `UNIFIED_STORE_PG_URL` réécrite dans le `.env` **vivant** (103 autres lignes identiques,
empreinte comparée avant/après), fichier écrit à 11:58:37Z ; arrêt de 12 processus RSM à 11:59:27Z ; relance à
11:59:33Z ; pièce récupérée avec `targetPath` hors dépôt puis supprimée par son nom, message marqué lu après
l'écriture. **Preuve à 12:11Z** : 1 session sous `seat.myia-po-2027.roo-extensions` (ouverte 12:11:02Z), **0** session
étiquetée `myia-po-2027` sous `unified_store` ; journal serveur : 97 autorisations `user=seat.myia-po-2027` depuis
11:56Z. Nettoyage : `attachments_delete` (uuid `82817291-a973-40c4-b763-e4d3da645658`) → 0 ligne pour ce `message_id`
et 0 pièce `seat-%` au total ; fichier local supprimé ; commentaire d'issue `8306531653` ; ACK au siège avec la
demande de la date et de la taille de sa copie de restauration (03/01) et **le feu vert de détruire sa sauvegarde
hors dépôt de l'ancien `.env`** (elle porte les identifiants du compte partagé).

**Tirs de rattrapage — pourquoi.** Le « oui » de po-2027 est arrivé à 11:46Z et sa « dépose » à 11:48Z, **pendant sa
passe** : le tir de rattrapage de 11:56Z a permis le dépôt dans la fenêtre. Sans lui, le siège serait resté sans
bascule jusqu'à son repli de 21:41Z — **12 h perdues**, pas une journée. Règle retenue : un siège ne voit la pièce
que pendant sa passe ; un « oui » arrivé après le tir d'ouverture doit être rattrapé dans les 15 minutes. Trois
tirs de rattrapage armés (11:56Z, 12:56Z, 13:26Z) ; à re-armer après chaque ouverture de fenêtre de la journée.

**Copies de restauration `.env` — mesures du 02/01.**
- *ai-01* (07:27Z) : copie 6 243 o, horodatage de contenu 01/01 21:28:55Z, 1 marqueur de rôle de siège, 0 ligne
  `unified_store:` ; tâche `RSM-backup-mcp-env-daily` passée à 07:17:01Z (résultat 0). **Ce qui date la copie est
  l'estampille de son instantané** (`.env.bak.20270102-081702`), pas le mtime du fichier : `Copy-Item` conserve
  l'horodatage de la source, donc le mtime date le contenu.
- *po-2024* (10:47Z) : sa copie était **antérieure à sa bascule** (30/12 21:13:30Z, 4 462 o, 0 ligne de rôle de
  siège) ; la tâche quotidienne **n'existe pas sur ce poste** ; refaite à la main → 4 505 o, 1 ligne de rôle de siège,
  0 ligne `unified_store`, copie hors site écrite avec le mot de passe masqué. **Ces comptages suffisent comme preuve.**
- *po-2023* : son « oui » est arrivé sans marquer le DM de préalable lu — **un siège peut lire et répondre sans
  marquer le message lu** ; « non lu en base » ne prouve donc pas « non vu ».

**État de la chaîne : 4 sièges basculés et prouvés** (ai-01, po-2025, po-2024, po-2027) ; restent **po-2023,
po-2026, po-2028, web1, web2**. Le retrait du compte partagé et le plafond `pg_hba` (gestes 3 et 5) restent
conditionnés au **dernier** siège basculé (décision (b) du coordinateur, 01/01 23:04Z) ; 04/01 est une date de
relecture, pas un couperet.
