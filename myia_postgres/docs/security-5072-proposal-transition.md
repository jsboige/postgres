# #5072 — propale de transition « (c) puis (a) puis (b) »

**Pour qui :** le mainteneur. **Quand :** 15/12/2026, après son accord relevé au relevé c0357
(« OK pour c puis a puis b. Sinon b résoudrait peut-être les pbs de sécurité RDP. Me faire une propale
et on décidera ensemble. En tout cas il faudra une transition smooth quoiqu'on décide » — rapporté par
`myia-ai-01:CoursIA`, message `ai01-c0357-relay-myia-ai-01-postgres`, **RAPPORTÉ**, non tapé en session).

**Ce que ce document propose :** l'ordre, le coût et le retour arrière de chaque étape, pour passer de
l'état actuel à l'accès « certificat par machine » puis au « réseau privé, port fermé », **sans coupure
pour les sièges**.

**Étiquettes :** MESURÉ = constaté sur le serveur ou sur un conteneur jetable à la date citée ;
SUPPOSÉ = non vérifié, dit comme tel ; À VÉRIFIER = ce qui doit être mesuré avant de promettre quoi que ce soit.

---

## 1. Où l'on en est (mesuré le 15/12 ~20:05Z, lecture seule)

| Élément | État |
| --- | --- |
| Comptes | 2 rôles : `store_admin` (superutilisateur, accès par le socket local du serveur) et `unified_store` (simple rôle lecture/écriture, **plus** superutilisateur) |
| Sessions clientes | 63 sessions, **toutes** sur `unified_store` ; 0 sur `store_admin` |
| Rôles par siège (`seat.*`), groupe `store_fleet` | **absents** |
| Plafond `pg_hba` | **pas installé** : 7 règles, la dernière ouverte `host all all all scram-sha-256` |
| Adresse vue par le serveur | une seule pour tout le monde (`172.17.0.1`, la passerelle Docker) — l'origine réelle est masquée |
| Chiffrement | TLS disponible ; des sessions arrivent encore en clair selon l'instant (6 à 48 mesurées les 05–11/12) |

Ce qui est prêt pour la suite : le rôle d'administration séparé (**étape (c) 1**, appliquée le 11/12) ;
les scripts de l'étape 2 de (c) — rôle nominatif par siège + plafond `pg_hba` — relus trois fois,
répétés sur conteneur jetable, **rien d'appliqué en production** (`security-5072-roles-dedies.md`).
Aucun certificat client n'est préparé ni mesuré (a). Aucun réseau privé n'existe sur ai-01 à ce jour
(constat du 04/12, non re-mesuré depuis) : (b) est un chantier réseau, pas un réglage de la base.

---

## 2. La propale en une table

« Coupure » = interruption de service pour un siège. « Retour arrière » = ce qu'on rejoue pour revenir
à l'état d'avant l'étape, sans perte de données.

| # | Étape | Qui | Coupure | Retour arrière | Close quand |
| --- | --- | --- | --- | --- | --- |
| 0 | **(c) 1** : compte d'administration séparé | lane postgres | aucune | gardé, refusé tant qu'un siège existe | **faite** le 11/12 |
| 1a | **(c) 2** : un siège pilote reçoit son rôle nominatif et bascule sa chaîne de connexion — sans plafond | lane postgres crée le rôle ; le siège pilote modifie **son** `.env` et relance son MCP | **quelques secondes** pour ce seul siège (reconnexion du pool) | le siège revient à son ancienne chaîne ; le rôle est retiré (`--remove`) | le pilote est vu en TLS sous son rôle dans `pg_stat_activity`, et écrit normalement |
| 1b | **(c) 2** : plafond `pg_hba` installé, **avec le pilote sur la liste** ; les 8 autres sièges basculent un par un (un geste chacun : rôle + place sur la liste + preuves + fichier de crédentials) | lane postgres pour le serveur ; chaque siège pour sa chaîne | aucune pendant le geste serveur (rechargement, pas de redémarrage) ; quelques secondes par siège qui bascule | plafond retiré en une commande (règle ouverte d'origine restaurée) ; chaque siège retiré individuellement | les 9 sièges écrivent sous leur rôle |
| 1c | **(c) 2** : retirer le compte partagé `unified_store` de la liste d'accès | lane postgres | **immédiate** pour un siège qui aurait raté sa bascule (le script refuse tant qu'une session partagée est ouverte ; liste nominative) | remettre `unified_store` sur la liste, en une commande | plus aucune session sur le compte partagé |
| 1d | **(c) 2** : journal des connexions (`log_connections`) pour que chaque siège soit nommé dans le journal | lane postgres | **un redémarrage propre du conteneur, ~2 minutes** (mesuré le 11/12), dans une fenêtre annoncée | remettre le réglage, rechargement | journal montrant les connexions réussies avec le rôle du siège |
| 2 | **(a)** : certificat par machine — le serveur accepte le siège sur présentation de son certificat, en plus ou à la place du mot de passe | lane postgres pour le serveur ; chaque siège pour son fichier de certificat | **à mesurer** — visé : aucune pour les sièges (rechargement de `pg_hba`), au pire quelques secondes | remettre la règle mot de passe ; révoquer un certificat | les 9 sièges se connectent par certificate et plus par mot de passe |
| 3 | **(b)** : réseau privé, port public fermé | chantier réseau (voir §4) | **à mesurer** — visé : aucune si le chemin privé est prouvé avant de fermer | rouvrir la publication le temps de la transition | `pg.myia.io:5432` ne répond plus de l'extérieur ; les 9 sièges passent par le réseau privé |

**Rien de ce tableau n'est appliqué.** Les seules décisions prises sont : (c) d'abord, (b) ensuite
(06/12, GitHub #5072), et l'ordre c → a → b (relevé c0357, 15/12). Une seule question reste ouverte
sur le déroulé de l'étape 1 : **le pilote d'abord (1a puis 1b) ou le plafond d'abord** (le plafond est
installé seul, avec le compte partagé sur la liste, puis chaque siège — pilote en premier — est créé
sous le plafond). La lane recommande **le pilote d'abord** : la chaîne complète est validée sur un seul
siège avant d'être répétée huit fois, et le pilote sert de preuve au plafond.

---

## 3. Pourquoi c'est « smooth » (ce que chaque siège vit)

1. **Rien ne change pour un siège tant que son propre `.env` n'est pas modifié.** Le compte partagé
   reste ouvert et sur la liste d'accès jusqu'à ce que les 9 sièges soient basculés et vérifiés (1c).
   Un siège non encore basculé continue de fonctionner normalement.
2. **Un seul siège à la fois**, le pilote en premier ; chaque bascule = une ligne dans un fichier
   `.env` et un redémarrage du MCP ⇒ quelques secondes de reconnexion, aucun redémarrage du serveur.
3. **Chaque geste se défait seul**, dans un ordre connu (`security-5072-roles-dedies.md`, « Retour
   arrière — l'ordre ») : geste 8 → un siège → le plafond → le groupe → étape 1. Le retour arrière du
   plafond restaure une sauvegarde **vérifiée restaurable** ; le retrait d'un siège prouve son absence.
4. **Un geste serveur à coupure** seulement : le redémarrage de ~2 minutes pour le journal des
   connexions (1d), dans une fenêtre annoncée sur `workspace-postgres`. Le plafond s'installe par
   rechargement (pas de redémarrage) ; les sessions d'un siège qui bascule se renouvellent à la
   reconnexion de son pool (mesuré sur jetable).
5. **La surveillance sait lire les états nouveaux** : la sonde de poignée de main distingue
   `PG OK`, `PG OK (access list)` (attendu après 1c, **pas** une panne) et `PG FAIL` ; elle est
   paramétrable et a été répétée sur un conteneur jetable. Chaque geste est annoncé **avant** sur
   `workspace-postgres`, contrôlé à l'instant T, et le journal serveur est relu après.
6. **Les secrets ne transitent par aucun canal lu par un agent** : mot de passe de siège remis par un
   fichier neuf (`create-seat-role.sh`), ignoré de git, hors de `myia_postgres/.env` ; jamais par un
   tableau de bord, une issue, un message ni la sortie standard.
7. **Les étapes (a) et (b) ne démarreront pas sans leur propre répétition à blanc** et sans une
   seconde propale chiffrée (coût, coupure, retour arrière mesurés) : ce document ne fait que fixer
   l'ordre et les principes.

---

## 4. Ce que (a) et (b) demandent encore — les inconnues, dites

### (a) un certificat par machine

- **Ce que c'est** : chaque machine reçoit un certificat client (et sa clé), délivré par une autorité
  interne à la flotte. Le serveur reconnaît le siège au certificat présenté dans la négociation TLS ;
  on peut alors retirer le mot de passe de la connexion (ou le garder en second facteur).
- **Ce qui doit être vérifié avant de promettre zéro coupure** (À VÉRIFIER, non mesuré) :
  1. **le client** : la bibliothèque PostgreSQL utilisée par `roo-state-manager` (côté
     `roo-extensions`) sait-elle présenter un certificat client dans la chaîne de connexion ? Si non,
     c'est un chantier client d'abord, et (a) attend ;
  2. **le serveur** : l'ajout de l'autorité (`ssl_ca_file`) et de la règle `hostssl … cert` se fait par
     rechargement ou exige un redémarrage — à mesurer sur jetable ;
  3. **la révocation** : un certificat perdu se révoque par liste (CRL rechargée) ; vérifier le coût
     réel de cette liste ;
  4. **une machine = un siège** ? Un certificat par machine identifie la machine ; le rôle nominatif
     de (c) identifie le siège — les deux se lient par le nom porté dans le certificat. Un poste qui
     héberge plusieurs sièges (ai-01 en héberge plusieurs) a besoin d'autant de certificats que de
     sièges, ou d'un certificat par siège : à trancher dans la propale (a).
- **Ce que (a) apporte après (c)** : le mot de passe d'un siège ne suffit plus à se connecter (un
  secret volé sur disque ne sert plus sans la clé du certificat) ; un départ de machine se révoque
  d'un geste. **Retour arrière** : remettre la règle mot de passe, rechargement.

### (b) réseau privé, port public fermé

- **Ce que c'est** : les 9 sièges joignent la base par un réseau privé (VPN ou maillage équivalent) ;
  le port publié sur Internet (`pg.myia.io:5432`) et le port de l'hôte (`0.0.0.0:5433`, publié par
  Docker) n'acceptent plus rien venant de l'extérieur.
- **Qui porte quoi** (hors de cette lane pour l'essentiel) :
  - la redirection `pg.myia.io:5432 → ai-01:5433` : `myia-po-2023:IISManagement` (propriétaire de
    la NAT) ;
  - le chemin privé lui-même et son mode d'accès en itinérance : **à recenser puis à choisir** (le
    user a tranché le 06/12 : pas de liste fixe d'adresses autorisées — Q-pg-2) ;
  - côté base : arrêter de publier le port sur toutes les interfaces (lier à l'adresse privée ou
    `127.0.0.1` dans la composition), retirer les règles publiques de `pg_hba`, adapter les deux
    sondes de la surveillance (un port public fermé devient l'état attendu).
- **La remarque du mainteneur sur RDP** : un réseau privé de flotte ne concerne pas que la base —
  il retirerait aussi RDP de l'exposition publique. **Cette lane ne touche pas à RDP** ; c'est un
  chantier des lanes réseau / Maintenance / IISManagement. La remarque est consignée ici et dans
  l'entrée `ASK-USER` de la lane (registre `global`) pour que le choix du chemin privé soit instruit
  comme un sujet de flotte, pas comme un réglage de Postgres.
- **Ce qui ne change pas** : la base reste sur ai-01, un seul exemplaire, sans réplication (décision
  du 29/05) ; la sauvegarde quotidienne passe par le socket local, elle n'est pas concernée.

---

## 5. Ce qui est demandé au mainteneur — en forme fermée

- **Q-PG-4** — #5072 : validez-vous cette propale, et par quel ordre pour finir (c) —
  **(a)** la propale telle quelle, **le siège pilote d'abord** (recommandé par la lane) ;
  **(b)** la propale telle quelle, **le plafond d'accès d'abord** ;
  **(c)** une autre combinaison (la dire) ?
- **Sans réponse** : rien ne change (compte partagé, port public ouvert). **Échéance : aucune.**
- **Close quand** : réponse ici (entrée `ASK-USER` de la lane sur le dashboard `global`) ou sur
  `workspace-postgres`.
- **Aucun geste manuel de la part du mainteneur n'est requis pour cette réponse** : elle est une
  décision. Si (b) est choisi plus tard, le chantier réseau demandera une fenêtre UAC/NAT portée par
  sa lane propriétaire — préparée à ce moment-là, pas maintenant.

---

## 6. Sources

- `myia_postgres/docs/security-5072-step1.md` — étape (c) 1, appliquée le 11/12 (ce qui a changé,
  vérifier, retour arrière).
- `myia_postgres/docs/security-5072-roles-dedies.md` — (c) 2 : rôle par siège, plafond `pg_hba`,
  les 8 gestes, les deux ordres, revues, retour arrière, commandes mot pour mot.
- `myia_postgres/docs/security-option-c-dryrun.md` — essai à blanc du 05/12 (43/43 sur 43).
- Les mesures citées (sessions en clair, tentatives de noms de rôle, adresses masquées) sont datées
  dans les documents ci-dessus ; l'état « où l'on en est » est relu le 15/12 ~20:05Z (lectures seules :
  `apply-5072-step1-production.sh status`, `apply-5072-step2-hba.sh --check`).
- Relais du mainteneur : message `ai01-c0357-relay-myia-ai-01-postgres` (15/12 18:21Z, RAPPORTÉ).
