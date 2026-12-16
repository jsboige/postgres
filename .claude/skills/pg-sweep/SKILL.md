---
name: pg-sweep
description: Sweep de surveillance 12h de la lane myia-ai-01:postgres (store unifié de conversations, prod critique 9 machines) — container, DB vitals (staleness ingestion, poison floor 15k), backup du jour sur LES DEUX jambes (GDrive + USB F:), schtask, disques, endpoint pg.myia.io, inbox, puis synthèse [DONE] sur workspace-postgres et re-arm du cron. À invoquer à chaque cycle de veille (cron 12h, 07:53/19:53 heure locale) ou manuellement via /pg-sweep.
---

# Sweep surveillance postgres (lane myia-ai-01:postgres)

Cadence : 12h (07:53 / 19:53, heure locale — l'expression est `23 7,19 * * *`, le tir arrive avec un décalage fixe d'une demi-heure). Durée typique ~3 min, plus si le journal serveur demande un regard (§1b, §1c). Tout est en lecture, sauf les posts dashboard et le self-heal backup documenté ci-dessous. Ne JAMAIS échoer de secret (le mot de passe vient de `myia_postgres/.env`, utilisé en mémoire uniquement).

Contexte : le store est l'index unifié des conversations de TOUTE la flotte (9 machines écrivent ; ~16,5k conversations, ~7,4M messages, ~4,2 GB au 31/10/2026). Résilience = backup + ré-ingestion (décision user 2026-05-29 : pas de réplication).

## 1. Sondes locales (script canonique)

```powershell
& D:\postgres\myia_postgres\scripts\monitoring\pg_lane_sweep.ps1
```

Sorties attendues : `postgres_production | postgres:18-trixie | Up ... (healthy) | 0.0.0.0:5433->5432` · comptes non nuls · `activity_staleness_min` faible (la ligne de conversation) **et, en §2b, `last_msg_age_min` faible pour chaque siège — ce sont les messages stockés, la vraie mesure de vie du store** · `ingest_staleness_h` (créations seulement, peut rester à 1–2 h sur un store parfaitement vivant) · `ssl=on` · dump du jour présent sur les DEUX jambes · schtask Last Result = 0 · endpoints OPEN.

## 1b. Après un redémarrage ou une extinction de l'hôte — lire la fenêtre de coupure dans le journal serveur

`docker ps` ne dit rien d'une coupure passée. Recette (validée 12/12) : `docker logs -t postgres_production > .tmp\pg-prod-log-<date>.txt 2>&1` (~7 Mo pour 9 jours), puis chercher `starting PostgreSQL|was interrupted|not properly shut down|was shut down|ready to accept`. Début de coupure = « last known up at » (arrêt brutal : dernier point de contrôle écrit) ou « was shut down at » (arrêt propre) ; fin = « database system is ready to accept connections ». Couverture : les deux horodatages (Docker en tête de ligne, serveur en début de ligne) doivent concorder et encadrer la fenêtre. Entre deux coupures, des points de contrôle toutes les 5 min et un plus grand silence de ~250 s prouvent que le serveur a tourné — ce qui tranche « la VM était-elle arrêtée ? » pour tout conteneur du même moteur. Bornes d'une fenêtre : comparer en chaînes les 19 premiers caractères de l'horodatage, jamais une expression régulière sur les minutes (12/12 : un tel filtre a exclu 07:20–07:39 et produit un faux silence de 23 min).

Lecture outillée (depuis le 13/12) : `python -I myia_postgres\scripts\monitoring\pg_serverlog_scan.py .tmp\pg-prod-log-<date>.txt` — fenêtre, plus grand silence, niveaux, compteurs nommés (annulations, attentes de verrou, processus tués, refus d'authentification, sondes de protocole), tableau par heure UTC, instruction de chaque requête annulée, détenteur et file de chaque attente de verrou. Limiter le dump à la fenêtre du cycle : `docker logs -t --since <heure UTC du cycle d'avant> postgres_production > .tmp\pg-prod-log-<date>.txt 2>&1`. Lecture seule ; `--self-test` contrôle l'analyseur sur un échantillon embarqué.

## 1c. Requêtes des clients annulées pour dépassement de délai (`statement timeout`)

**À chaque cycle**, dans la fenêtre du journal serveur depuis le cycle d'avant : compter `canceling statement due to statement timeout`, et `could not accept SSL connection` par heure. Le serveur n'a pas de délai (`statement_timeout = 0`) : c'est celui du client. Ce n'est ni une coupure ni une perte — une requête a dépassé le délai que le client s'est fixé — mais c'est le **seul signe serveur d'un store lent**, et les sondes du §1 ne le voient pas (conteneur sain, poignées de main `PG OK`). Relevé 12/12 : **132 annulations depuis le 03/12, par salves** (47 le 10/12 à 01h, 18 le 11/12 à 18h, 13 le 12/12 de 16:51Z à 17:04Z, 1 à 18:35Z ; 4 le 13/12 de 15:00:40Z à 15:00:58Z — **137 au 13/12 19:00Z**) ; connexions fermées pendant la négociation TLS : 2 à 12 par heure au calme, 48 puis 117 pendant l'incident mémoire de la VM Docker du 12/12, 41 puis 24 le 13/12 à 12h et 17h (cause non mesurée).

- **0** → rien à dire. **Une salve (≥ 5 dans une heure)** → `[WARN]` sur le tableau de bord `machine` : les heures, ce que le client en a vu, et la corrélation hôte si une lane en a ouvert un incident (corrélation ≠ preuve).
- **Ce que le client a vu** : `%TEMP%\roo-state-manager-logs\roosync-<date>-<pid>.log` sur ai-01, **un fichier par processus, horodatés en UTC** (vérifié le 12/12 : la seconde d'annulation 18:35:32 du client est la même seconde que celle du journal serveur) ; chercher `canceling statement`, `batch read failed`, `Tool call SLOW`. Exemple 12/12 : `[archive-pg] batch read failed — the file answer stands` (repli). Chercher aussi `Shutdown already in progress` : une salve d'arrêts de processus RSM sur le poste client accompagne les annulations (mesuré 12/12 : 16:51Z–17:04Z).
- **Depuis le 13/12 07:27Z, `log_lock_waits` et `track_io_timing` sont à `on` en production** (rechargement seul ; retour arrière = deux `ALTER SYSTEM RESET` ; dossier et premières lectures : `myia_postgres/docs/observability-settings.md`). Lire ainsi : (1) une annulation **sans** ligne `still waiting for` aux mêmes minutes n'est pas une attente de verrou — mesuré 13/12 : les 4 annulations de 15:00Z sont le `census` d'un client d'ai-01 (`[archive-pg] tagged census timed out`), borné à 2,5 s par le pool d'archives du client lui-même ; (2) une ligne `still waiting for` nomme le détenteur, la file et l'instruction — mesuré 13/12 10:07:54Z : 5 sessions en attente de 3,2 s sur `INSERT INTO roosync_dashboard_locks … ON CONFLICT DO NOTHING`, sans annulation ni interblocage ; (3) `pg_stat_io`, ligne `client backend` / `relation` / `normal` : temps de lecture cumulé depuis la mise en service, rapporté aux lectures du même intervalle (mesuré 13/12 : ≈ 0,3 ms par bloc) — le disque n'est pas en cause quand ce chiffre reste faible. **Non mesuré** : les temps d'écriture WAL (`track_wal_io_timing` à `off`) et les instructions qui débordent sur fichiers temporaires (`log_temp_files` à `-1`) — deux réglages de plus, à répéter sur conteneur jetable et à annoncer avant tout geste.
- **Depuis le 15/12 19:38Z, le `census` par clé est servi par deux index partiels** (migration 014 du client — roo-extensions#5382 / ms#2210 ; dossier et procédure : `myia_postgres/docs/migration-014-census-indexes.md`). Mesuré sur le store le 15/12 19:42Z, clé `workspace-CoursIA` : 434–605 ms → 20–49 ms, mêmes 521 lignes. Les dépassements de borne d'un `census` doivent donc cesser — **à confirmer cycle après cycle** : le prédicat indexé n'entre en service qu'avec le bump de `mcps/internal` côté client. Contrôle à chaque cycle (lecture seule) : `SELECT c.relname, i.indisvalid FROM pg_index i JOIN pg_class c ON c.oid=i.indexrelid WHERE c.relname IN ('idx_roosync_dash_msgs_tags_lower','idx_roosync_dash_msgs_leading_token');` — attendu 2 lignes à `t`.
- **Ne pas confondre** avec un processus serveur tué (`server process … was terminated by signal`, `reinitializing`) : ça, c'est une coupure de sessions, à lire au §1b.

## 1d. Qui se connecte au port publié — instants appariés hôte ‖ serveur (`pg_peer_map.ps1`)

Le serveur ne voit qu'une adresse pour toutes les sessions (`172.17.0.1`, passerelle Docker) et `log_connections` est à `off` : le journal serveur ne sait pas dire d'où vient une session, pas même un mot de passe refusé. L'hôte, lui, voit l'adresse réelle de chaque connexion sur le port publié. Depuis le 15/12 :

```powershell
pwsh -NoProfile -File D:\postgres\myia_postgres\scripts\monitoring\pg_peer_map.ps1
```

Lecture seule (~1 min : 8 instantanés à 7 s d'écart, `-Samples`/`-IntervalSeconds` pour changer). Chaque instantané lit `Get-NetTCPConnection -LocalPort 5433 -State Established` (comptes par adresse distante) et `pg_stat_activity` côté serveur (sessions par siège, lues dans `application_name` = `roo-state-manager:reader|writer:<machine>:build-<id>`, 3ᵉ champ). Une adresse publique est **attribuée par mesure** quand un siège — et un seul — tient à peu près le même nombre de sessions à chaque instantané où l'adresse en tient une (écart ≤ 2, 3 instantanés avec connexion au minimum ; un trou isolé toléré, deux consécutifs disqualifient ; à partir de 6 instantanés avec connexion, **une lecture isolée à plus de 2 d'écart tolérée** — un pool peut se fermer entre la lecture hôte et la lecture serveur —, deux consécutives ou deux en tout disqualifient ; plusieurs sièges qui passent la tolérance → le plus proche décide, égalité = ambiguë). Les échecs d'authentification, eux, ne sont pas attribuables côté serveur : ni `application_name` ni adresse source.

Sorties attendues : §1 instantanés appariés avec `hors-nom=` et `hors-role=` · §2 tableau des adresses (`loopback`, `privee`, `site` = adresse résolue de `pg.myia.io`, les sièges du réseau local arrivent avec elle par NAT miroir — listées, non jugées ; `publique` jugées) · §3 sessions sans préfixe flotte · §4 verdict.

| Exit | Sens | Action |
|---|---|---|
| `0` | toute adresse publique est attribuée, aucune session d'un autre rôle sans préfixe | rien |
| `1` | une adresse publique n'est pas attribuée (non appariée, ambiguë, ou vue trop peu) | `[WARN]` sur `workspace` : l'adresse, son vecteur, le verdict ; relancer `-Samples 14` ; si elle reste étrangère, la signaler (adresse + heures, c'est tout — rien n'est identifiable côté serveur) |
| `2` | une session client d'un **autre rôle que `unified_store`** porte une `application_name` sans le préfixe flotte | `[ERROR]` : §3 liste rôle, adresse, état, heure de début ; vérifier à la main (l'outillage #5072) — pas un geste de coupure |
| `3` | l'outil n'a pas pu mesurer (`psql` par docker en échec) | lire la cause, ne pas conclure |

- **`hors-nom` n'est pas une alerte** : sessions du rôle `unified_store` sans `application_name` — mesuré 15/12 : lectures courtes de `roosync_dashboards` via la passerelle toutes les ~20 s, TLS on ou off (le `pg_dump` de la lane et la sonde du §6 se ressemblent). C'est une note.
- **Mesures du 15/12 (8 instantanés, 07:26 → 08:02Z, trois passages)** : `127.0.0.1` = ai-01 · `51.75.200.22` = myia-web2 · `37.187.180.135` = myia-web1 · `92.184.113.10` = myia-po-2027 · `192.168.0.54` = myia-po-2028 (un passage) · `90.65.170.144` (adresse du site, NAT miroir) et `192.168.0.*` = sièges du réseau local, non jugés. **Les adresses changent (itinérance, IP publique dynamique) : re-mesurer, ne pas recopier ce tableau.**
- `-SelfTest` : rejoue l'appariement sur les instantanés du 15/12, sans rien toucher (24 contrôles ; échoue en code 1 si le matcheur dérive).

## 2. Jugement (seuils)

| Sonde | OK | WARN | ERROR |
|---|---|---|---|
| Container | Up (healthy) | Up (unhealthy) | Absent/Exited/Restarting |
| `activity_staleness_min` (dernière ligne de conversation rafraîchie, `conversations.last_ts` — rafraîchie même quand aucun message n'arrive) | < 60 | 60–720 | > 720 |
| `last_msg_age_min` par siège (§2b — âge du dernier **message stocké**, parmi les conversations rafraîchies depuis 2 h) | < 60 | 60–720 | > 720 |
| `stalled` par siège (§2b — conversations actives dont les messages stockés s'arrêtent > 30 min avant l'activité déclarée) ; `NO_TOUCH_2H` = siège muet | 0 | ≥ 1 → défaut client, router (pas un geste serveur) ; `NO_TOUCH_2H` → router vers le siège | — |
| §2c `fleet_role_super` — le compte des sièges (`unified_store`) ne doit **pas** être superutilisateur (décision user #5072, appliquée le 11/12) | `false`, et `admin_role_super=true` | — | `true` → régression ou retour arrière en cours : [WARN], lire `myia_postgres/docs/security-5072-step1.md`, ne pas « corriger » à la main |
| `ingest_staleness_h` (dernière **nouvelle** conversation — ne mesure que les créations, pas les écrits) | < 12 | 12–24 | > 24 |
| `conversations` | ≥ 15 000 | 10 000–15 000 | < 10 000 → suspicion poison |
| Dump du jour (après ~04:00) | 2/2 jambes | 1/2 (dégradé) | 0/2 |
| Schtask Last Result | 0 | — | ≠ 0 |
| Log backup | finit « Backup done » | WARN de retry | « Backup INCOMPLETE » / s'arrête avant la fin |
| C: libre | > 100 GB | 50–100 GB | < 50 GB (VHDX docker_data ~663 GB sur C:) |
| F: (USB Desk SSD) | monté | absent → jambe locale morte | — |
| localhost:5433 | OPEN | — | fermé |
| pg.myia.io:5432 | OPEN | fermé (NAT/box) mais 5433 OK | les deux fermés |
| §6 `host-published` — handshake PostgreSQL réel via la règle de publication Docker | PG OK | — | PG FAIL alors que le conteneur est Up → **règle NAT perdue** (voir §4) |
| §6 `public` — handshake réel via `pg.myia.io:5432` | PG OK | PG FAIL mais `host-published` OK (NAT de la box) | — |
| §6 `PG OK (access list)` — le serveur **répond** et refuse le compte partagé *avant* le mot de passe | **attendu après le geste 8** de l'étape 2 (#5072) : le compte partagé est hors de la liste d'accès du plafond. Ce n'est PAS une panne. | — | un refus **alors que le compte partagé est encore sur la liste** = les sièges sont coupés → `[ERROR]`, ne pas redémarrer sur ce seul motif : mesurer d'abord |
| §1d `pg_peer_map.ps1` — adresse publique non attribuée / session hors rôle | exit 0 | exit 1 (adresse publique non attribuée → `[WARN]` workspace) | exit 2 (session d'un autre rôle que `unified_store` sans préfixe flotte → `[ERROR]`) |
| §1c index du `census` (migration 014) — les deux index `idx_roosync_dash_msgs_tags_lower` et `idx_roosync_dash_msgs_leading_token` | 2 lignes, `indisvalid = t` | — | absent ou `f` → `[WARN]` : un build interrompu laisse un index INVALID (`DROP INDEX` puis reconstruire, hors transaction) ; lire `docs/migration-014-census-indexes.md` |

**Un conteneur vivant n'est pas un port vivant.** Un `wsl --shutdown` sur l'hôte (MAJ NVIDIA, compaction VHDX, reboot) fait tomber les règles NAT Docker — rapporté par Maintenance#434, et cohérent avec mes mesures du 28/11 : le conteneur reste « Up (healthy) », PostgreSQL est prêt, et les clients sont en `pg-unavailable` (02:03:45Z → 02:17:40Z, ~14 min sur toute la flotte). Le TCP-connect seul ne le voit pas : juger sur §6.

**Une ligne de conversation active n'est pas un message stocké.** Mesuré le 10/12/2026 : `activity_staleness_min=0` alors que 22 conversations vivantes sur 8 sièges ne recevaient plus aucun message (jusqu'à 90 h). Cause client (code de `roo-state-manager`, pas le serveur) : une session rouverte dans un nouveau processus après une compaction démarre une nouvelle chaîne de messages ; l'indexeur ne mappe que cette chaîne, et l'écrivain n'envoie que les `seq` supérieurs au plus grand `seq` stocké (`selectNewMessageRows`) ⇒ tout est écarté, sans erreur, tant que la nouvelle chaîne n'a pas dépassé l'ancienne. Signature de blocage : `stalled` (§2b). `msg_count` déclaré < lignes stockées **ne suffit pas** (mesuré 12/12 : 1 753 conversations en écart, 2 bloquées seulement ; l'excédent est fait de messages distincts — index `UNIQUE (task_id, seq)`, lignes = `seq` distincts = contenus distincts sur les six plus lourdes — **rien à purger**). Deuxième cause, plus rare : un caractère NUL dans le JSON d'un appel d'outil fait refuser le lot par le serveur (`unsupported Unicode escape sequence` au journal). Dans les deux cas : **aucun geste serveur** — relever (siège, workspace, heures) et router vers `myia-ai-01:roo-extensions` (propriétaire du code) et le siège ; les transcriptions sources sont intactes.

`conversations` < poison floor → **[ASK] immédiat**, ne JAMAIS restaurer/dropper sans GO user explicite (chaîne complète : heure, count, dernier dump sain des deux jambes). Le poison-guard du backup (MinRows 15000) refuse déjà de sauvegarder une base écrasée.

## 3. Backup — check et self-heal

Le schtask `Postgres-Dump-Daily` (02:33/03:33 selon heure d'été, `StartWhenAvailable` → rattrape au réveil) lance `backup-pgdump.ps1` vers GDrive (`G:\Mon Drive\Backups-Cloud`) **et** USB (`F:\Backups\postgres-backups`). Retry borné 3×120 s par jambe ; une jambe en échec = exit 3 sans tuer l'autre (incident fondateur 30/10/2026 : copie GDrive morte → journée perdue, jambe unique). Les dumps sont rangés par jour : `<racine>\myia-ai-01\unified_store\<AAAA-MM-JJ>\unified_store-<AAAAMMJJ>.dump` — le premier niveau ne contient que des dossiers : lister récursivement avant de conclure « jambe vide ».

**Self-heal autorisé** (dump du jour absent après ~04:00, ou log tronqué) — le script est idempotent :

```powershell
pwsh -NoProfile -File D:\postgres\myia_postgres\scripts\backup-pgdump.ps1 -LocalCopyDir 'F:\Backups\postgres-backups' -SharedPath 'G:\Mon Drive\Backups-Cloud' -MinRows 15000
```

Précédents : 12/06/2026 (SYSTEM ne voit pas G:, corrigé en principal interactif) ; 30/10/2024+10 (G: transient au réveil → retry). Si G: absent au self-heal : `-SharedPath '-'` pour au moins sécuriser la jambe USB, et inversement.

## 4. Gestes permis / interdits

- **Panne = réparation sans GO** (mandat user 28/10) : `docker start postgres_production`, `docker compose -f myia_postgres\docker-compose.production.yml up -d`, re-run backup. Prévenir sur le dashboard dans le même cycle.
- **Règle NAT perdue** (conteneur Up, §6 `host-published` en PG FAIL) → `docker restart postgres_production`, **unitaire**. Un `docker start` sur un conteneur déjà Up ne refait pas la règle. Coupure côté base ≈ 1 s (mesuré 28/11 : arrêt propre 02:17:39,557Z → prêt 02:17:40,695Z), données intactes. Vérifier §6 après, prévenir dans le même cycle, et signaler l'événement hôte à ai-01:Maintenance.
- **§6 `PG FAIL` alors que le compte partagé est encore sur la liste d'accès** (le plafond #5072 est en place et le serveur refuse quand même) → les sièges sont **coupés**. Ce n'est pas le motif « règle NAT perdue » : **ne pas redémarrer sur ce seul motif**, mesurer d'abord (`apply-5072-step2-hba.sh --check --container postgres_production`, et la liste des sessions), puis `[ERROR]` sur le dashboard. Un `PG OK (access list)` n'est pas un FAIL : c'est l'état attendu après le geste 8.
- **Interdits sans GO user** : restore, drop/recreate DB ou volume, suppression de dumps, modification du schtask (une seule fenêtre UAC par lane, batchée).
- **Jamais `DROP FUNCTION roosync_dashboard_tags_lower(jsonb)`** tant qu'un hôte RSM tourne avec le prédicat indexé (code de ms#2210) : chacun de ses `census` échouerait jusqu'à son redémarrage. Retour arrière de la migration 014 = `DROP INDEX` ×2, puis la fonction **en dernier** ; ne pas remplacer non plus le corps de la fonction (l'index GIN en dépend).
- **Migration cliente sur le store** (demande d'une autre lane, même relais du coordinateur) : lire la PR (état, chaque revue et son état, chaque commentaire, le diff au commit de fusion) et le fichier au commit ; lire les formes des données réelles ; **répétition sur conteneur jetable** avec une copie des tables (privilèges du rôle des sièges, mêmes lignes, second passage, chemin d'échec, retour arrière) ; annoncer ; contrôler à l'instant T ; appliquer instruction par instruction sous un délai de session ; contrôler ; lire le journal serveur ; dossier dans `docs/`. Un plan **sans exécuter** = `EXPLAIN` sans `ANALYZE`, écrit dans son propre fichier. **Ne jamais restituer l'environnement du conteneur de production** (`docker inspect … Env` imprime `POSTGRES_PASSWORD`).
- **Comptes** (depuis le 11/12) : `unified_store` = rôle des sièges (lecture, écriture, `pg_dump`), **plus superutilisateur** ; `store_admin` = compte d'administration (migration, `createdb`, `pg_restore`, rôles) — `docker exec … psql -U store_admin`, socket local. Une erreur `permission denied` au journal après un geste de cette lane = mauvais compte, pas un droit à ajouter.
- **Outillage sécurité #5072** (`myia_postgres/scripts/security/`) : `apply-5072-step1-production.sh status|probe` — la **sonde est en lecture seule** (introspection des privilèges ; elle n'exécute plus aucune instruction destructive) ; `rotate-store-admin-password.sh --check` — vérifie que le mot de passe d'administration stocké ouvre encore, sans rien changer (le mot de passe lui-même vient de `/dev/urandom`, pas de `md5(random())`). **Ne jamais lancer `apply`/`rollback` en production sans répétition** sur un conteneur jetable portant le schéma de production, et ne jamais répéter sans nommer le conteneur (`PG_CONTAINER`) : un harnais qui l'a omis a fait tourner quatre rotations en production le 11/12.
- Restore = `pg_restore` d'un dump `-Fc` ; procédure de drill testée le 31/10/2026 (voir `myia_postgres/docs/`).

## 5. Inbox & dashboards

Inbox (`roosync_messages`) : vérifier les HIGH pour pertinence lane AVANT de marquer lu (mentions flotte ≠ lane). **Marquer par identifiant**, jamais `bulk_mark_read` sur « tous les non-lus » : il traite aussi les messages arrivés depuis la liste (12/12 : deux messages arrivés entre-temps ont été marqués lus sans être lus). DM adressé à la lane → répondre (ACK). Le dashboard workspace (`workspace-postgres`) est le canal primaire : tout y passe ([INFO]/[WARN]/[ERROR]/[ASK]/[DONE]).

## 6. Clôture

1. Synthèse **[DONE]** sur workspace-postgres (condensation auto OK) : counts + staleness, état backup (2 jambes), disques, incidents/escalades en attente.
2. **Re-arm du cron** : `CronList` → si le cron `pg-sweep` 12h expire dans < 24 h (auto-expiration **30 j**, mesuré le 30/11 — ré-armer tous les ~29 j), `CronCreate` `"23 7,19 * * *"`, `recurring: true`, avec le prompt **exact** de la lane, verbatim : « Cycle surveillance Postgres 12h (lane myia-ai-01:postgres) : invoque le skill pg-sweep, exécute toutes les sondes, juge selon les seuils, self-heal backup autorisé, poste [DONE] sur workspace-postgres, puis vérifie avec CronList que CE cron est encore vivant et re-arme-le s'il expire dans moins de 24 h (auto-expiration 30 j). » — puis relire par `CronList`. Le cron d'une session interactive se ré-arme DANS la session, jamais via tâche planifiée Windows. **Il est lié à la session** : après un redémarrage ou une extinction d'ai-01, plus aucune session ne le porte — dans toute nouvelle session, `CronList` (si vide : `CronCreate`) **avant** tout autre geste.
3. Escalades (règle user 14/07) : service dégradé même hors-lane → **[ERROR]/[WARN] + [ASK] + crossPost global**, router vers la lane propriétaire, ne pas remédier hors-lane.
4. **Question user ouverte** : une seule entrée `[ASK-USER]` par lane sur le `global`, en **une partie de moins de 4 096 octets** (au-delà, l'append est découpé en `[PART n/N]`). Le `global` condense souvent : vérifier que l'entrée est en vue vive dans le store (`roosync_dashboard_messages`, `dashboard_key='global'`, `archived_at IS NULL`) plutôt que par un `read`. L'organe `collect_open_user_questions.py` lit aussi le journal — une entrée archivée reste servie : ne pas reposer à chaque condensation, seulement sur changement.
