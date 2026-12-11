# #5072 — (c) rôles dédiés par siège, puis (b) réseau privé

Suite de [`security-5072-step1.md`](security-5072-step1.md). Décision du user du 2026-12-06 : **(c) d'abord** —
chaque siège utilise un identifiant dédié, nominatif, à privilèges minimaux, pas de compte partagé, pas de
superutilisateur pour les lanes ; **ensuite (b)** — l'accès se restreint au réseau privé.

L'étape 1 a retiré le statut de superutilisateur au compte partagé. Il reste, sous (c), à donner à chaque siège
son propre identifiant, puis à retirer le compte partagé. Ce document est la procédure que les autres lanes
attendent pour demander le leur.

## État actuel

| Rôle | Nature | Qui l'utilise |
|---|---|---|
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

   ```
   postgres://seat.<machine>.<workspace>:<mot de passe>@pg.myia.io:5432/unified_store?sslmode=require&application_name=<machine>:<workspace>
   ```

3. Confirmer sur `workspace-postgres`. La lane du serveur vérifie, dans `pg_stat_activity`, que les sessions
   du siège arrivent sous le nouveau rôle, en TLS, avec son nom.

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

### Qui porte quoi

| Volet | Lane |
|---|---|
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

### Décision déjà rendue, à ne plus redemander

Pas de liste fixe d'adresses autorisées : le user travaille en itinérance (Q-pg-2).
