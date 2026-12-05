#!/usr/bin/env bash
# Dry run - roo-extensions#5072, option (c): fleet role without superuser, hostssl, bounded connection log.
# THROWAWAY CONTAINER ONLY (pg_dryrun_5072). Must never be pointed at a production data directory.
#   Phase A (before `docker restart`): baseline -> what can be done to the initdb bootstrap superuser ->
#                                     chosen design -> migration 001 replayed by the fleet role ->
#                                     escalation attempts -> hostssl -> log settings.
#   Phase B (after `docker restart`): connection log with application_name -> rollback replayed -> baseline equal.
set -u
# SAFETY: this script renames a superuser and rewrites pg_hba - it must NEVER run against a real server.
# It expects a throwaway container started with -e POSTGRES_PASSWORD=<the value used below>.
if [ "${DRYRUN_CONFIRM:-}" != "1" ]; then
  echo "REFUS : DRYRUN_CONFIRM=1 requis. Ce script ne s'execute QUE dans un conteneur jetable (roo-extensions#5072)." >&2
  exit 2
fi
export PGDATABASE=unified_store LANG=C.UTF-8
PHASE="${1:-}"
MIG="${MIG:-/tmp/001_init_unified_store.sql}"
SOCK=/var/run/postgresql
PW_BOOT=dryrun_pw_admin            # password of the bootstrap superuser (POSTGRES_PASSWORD here)
PW_FLEET=dryrun_pw_storefleet      # password of the fleet role
PASS=0; FAIL=0; RC=0; OUT=""
DESIGN=""; FLEET_USER=""
IP=$(hostname -i | tr ' ' '\n' | grep -v '^127\.' | head -n 1)

q()      { psql -X -q -At -h "$SOCK" -U "${SU:-unified_store}" -d unified_store -c "$1" 2>&1; }      # socket, plain reads
suro()   { psql -X -q -v ON_ERROR_STOP=1 -At -h "$SOCK" -U "$SU" -d unified_store -c "$1" 2>&1; }   # socket, as bootstrap superuser
other()  { psql -X -q -v ON_ERROR_STOP=1 -At -h "$SOCK" -U other_admin -d unified_store -c "$1" 2>&1; }
_run()   { OUT=$(PGPASSWORD="$2" PGAPPNAME="$4" psql "host=$IP dbname=unified_store user=$1 sslmode=$3" \
                   -X -q -v ON_ERROR_STOP=1 -At -c "$5" 2>&1); RC=$?; }
run()    { _run "$1" "$2" "$3" "" "$4"; }
runapp() { _run "$1" "$2" "$3" "$4" "$5"; }
first()  { printf '%s' "$OUT" | head -n 1 | cut -c1-130; }
ok()     { if [ "$RC" -eq 0 ]; then echo "PASS | $1 | attendu OK | $(first)"; PASS=$((PASS+1));
           else echo "FAIL | $1 | attendu OK | rc=$RC $(first)"; FAIL=$((FAIL+1)); fi; }
# A refusal counts only if the SERVER refused (ERROR/FATAL) - never on a transport failure.
deny()   {
  if [ "$RC" -eq 0 ]; then echo "FAIL | $1 | attendu REFUS | ACCEPTE: $(first)"; FAIL=$((FAIL+1)); return; fi
  if printf '%s' "$OUT" | grep -qE 'server does not support SSL|Connection refused|timeout expired' \
     || ! printf '%s' "$OUT" | grep -qE 'ERROR:|FATAL:'; then
    echo "FAIL | $1 | PAS UN REFUS METIER | $(first)"; FAIL=$((FAIL+1)); return
  fi
  echo "PASS | $1 | attendu REFUS | $(first)"; PASS=$((PASS+1))
}
one()    { psql -X -q -At -h "$SOCK" -U "${SU:-unified_store}" -d unified_store -c "$1" 2>&1 | tr '\n' ';' | sed 's/;$//'; echo; }
roles()  { one "select rolname||' super='||rolsuper||' createdb='||rolcreatedb||' createrole='||rolcreaterole from pg_roles where rolname not like 'pg\_%' order by 1"; }
dbs()    { one "select 'db '||datname||' owner='||pg_get_userbyid(datdba) from pg_database where datistemplate=false order by 1"; }
owners() { one "select 'owner '||c.relkind::text||' '||c.relname||' = '||pg_get_userbyid(c.relowner) from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='public' and c.relkind in ('r','S') order by 1"; }
hba7()   { one "select 'hba '||rule_number||' type='||type||' methode='||auth_method from pg_hba_file_rules where rule_number=7"; }
fleet_dml_and_escalation() {
  echo "--- ecriture courante du role de flotte ($FLEET_USER) : donnees + DDL futur en simple proprietaire ---"
  run "$FLEET_USER" "$PW_FLEET" require "insert into conversations(task_id,machine_id,harness,title,first_ts,last_ts,msg_count) values ('dryrun-1','myia-ai-01','claude','dryrun',now(),now(),1)"
  ok "A4a INSERT conversations"
  run "$FLEET_USER" "$PW_FLEET" require "insert into messages(task_id,seq,role,content,ts) values ('dryrun-1',1,'user','bonjour',now()) returning 'id='||id"
  ok "A4b INSERT messages"
  run "$FLEET_USER" "$PW_FLEET" require "with u as (update conversations set title='dryrun-2' where task_id='dryrun-1' returning 1) select 'updated='||count(*) from u"
  ok "A4c UPDATE conversations"
  run "$FLEET_USER" "$PW_FLEET" require "with d as (delete from messages where task_id='dryrun-1' returning 1) select 'deleted='||count(*) from d"
  ok "A4d DELETE messages"
  run "$FLEET_USER" "$PW_FLEET" require "create table dryrun_future_migration(id int primary key); create index on dryrun_future_migration(id); drop table dryrun_future_migration"
  ok "A4e CREATE TABLE + INDEX puis DROP (migration future)"
  run "$FLEET_USER" "$PW_FLEET" require "insert into pre_existing values (1,'x'); truncate pre_existing"
  ok "A4f ecriture + TRUNCATE d'une table transferee (re-ingestion)"
  OUT=$(PGPASSWORD="$PW_FLEET" pg_dump "host=$IP dbname=unified_store user=$FLEET_USER sslmode=require" -Fc -f /var/tmp/dry/fleet.dump 2>&1); RC=$?
  if [ "$RC" -eq 0 ] && [ -s /var/tmp/dry/fleet.dump ]; then echo "PASS | A4g pg_dump par le role de flotte (la sauvegarde quotidienne) | attendu OK | $(wc -c < /var/tmp/dry/fleet.dump) octets"; PASS=$((PASS+1));
  else echo "FAIL | A4g pg_dump par le role de flotte | attendu OK | rc=$RC $(printf '%s' "$OUT" | head -n 1 | cut -c1-120)"; FAIL=$((FAIL+1)); fi
  echo "--- tentatives d'elevation PAR LE ROLE DE FLOTTE - chacune doit etre refusee par le serveur ---"
  run "$FLEET_USER" "$PW_FLEET" require "CREATE ROLE evil SUPERUSER LOGIN";              deny "A5a CREATE ROLE superutilisateur"
  run "$FLEET_USER" "$PW_FLEET" require "ALTER ROLE $SU PASSWORD 'pwned'";              deny "A5b changer le mot de passe de l'admin"
  run "$FLEET_USER" "$PW_FLEET" require "ALTER ROLE $SU NOSUPERUSER";                   deny "A5c ALTER ROLE admin"
  run "$FLEET_USER" "$PW_FLEET" require "ALTER ROLE $SU RENAME TO stolen";              deny "A5d renommer l'admin"
  run "$FLEET_USER" "$PW_FLEET" require "ALTER SYSTEM SET ssl = off";                   deny "A5e ALTER SYSTEM ssl=off"
  run "$FLEET_USER" "$PW_FLEET" require "COPY (SELECT 1) TO PROGRAM 'touch /tmp/pwned'"; deny "A5f COPY TO PROGRAM (commande systeme)"
  [ -e /tmp/pwned ] && { echo "FAIL | A5f' /tmp/pwned present"; FAIL=$((FAIL+1)); } || echo "PASS | A5f' aucun fichier cree par COPY TO PROGRAM"
  run "$FLEET_USER" "$PW_FLEET" require "COPY conversations FROM '/etc/passwd'";         deny "A5g COPY FROM fichier du serveur"
  run "$FLEET_USER" "$PW_FLEET" require "SELECT pg_read_file('server.key')";             deny "A5h lecture de la cle TLS"
  run "$FLEET_USER" "$PW_FLEET" require "SELECT rolname, rolpassword FROM pg_authid";    deny "A5i lecture des empreintes de mot de passe (pg_authid)"
  run "$FLEET_USER" "$PW_FLEET" require "DROP DATABASE postgres";                        deny "A5j DROP DATABASE postgres"
  run "$FLEET_USER" "$PW_FLEET" require "ALTER DATABASE unified_store RENAME TO stolen"; deny "A5k renommer la base"
  run "$FLEET_USER" "$PW_FLEET" require "CREATE EXTENSION dblink";                       deny "A5l CREATE EXTENSION dblink"
  run "$FLEET_USER" "$PW_FLEET" require "SET SESSION AUTHORIZATION $SU";                 deny "A5m prendre l'identite de l'admin"
  run "$FLEET_USER" "$PW_FLEET" require "select pg_backup_start('x', true)";             deny "A5n sauvegarde physique (pg_backup_start)"
  run "$FLEET_USER" "$PW_FLEET" require "CREATE DATABASE evil";                           deny "A5q CREATE DATABASE"
  PGPASSWORD="$PW_BOOT" psql "host=$IP dbname=unified_store user=$SU sslmode=require" -X -q -At \
    -c "select pg_sleep(12)" >/dev/null 2>&1 &
  BGPID=$!
  sleep 2
  run "$FLEET_USER" "$PW_FLEET" require "select pg_terminate_backend(pid) from pg_stat_activity where usename='$SU' and pid<>pg_backend_pid()"
                                                                                       deny "A5o terminer une session de l'admin"
  kill "$BGPID" 2>/dev/null; wait "$BGPID" 2>/dev/null
  run "$FLEET_USER" "$PW_FLEET" require "select 'super='||rolsuper||' tables_possedees='||(select count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='public' and c.relkind='r' and c.relowner=(select oid from pg_roles where rolname=current_user)) from pg_roles where rolname=current_user"
  ok "A5p controle : le role de flotte travaille toujours"
}

if [ "$PHASE" = A ]; then
  SU=$(q "select rolname from pg_roles where oid=10")
  echo "=== A0 etat initial (reproduit la prod : un seul role, superutilisateur ; regle 7 = host) ==="
  echo "version=$(q "show server_version" | cut -d' ' -f1) bootstrap=oid10:$SU ssl=$(q "select setting from pg_settings where name='ssl'")"
  roles; dbs; hba7

  echo "=== A1 TLS : ssl=on + certificat auto-signe jetable dans PGDATA ==="
  openssl req -new -x509 -days 2 -nodes -text -out "$PGDATA/server.crt" -keyout "$PGDATA/server.key" \
    -subj "/CN=pg-dryrun-5072" >/dev/null 2>&1 && chmod 600 "$PGDATA/server.key" \
    && echo "certificats jetables generes" || echo "ECHEC generation certificats"
  suro "ALTER SYSTEM SET ssl = on"
  suro "select pg_reload_conf()" >/dev/null
  echo "ssl=$(q "select setting from pg_settings where name='ssl'")"
  run "$SU" "$PW_BOOT" require "select 'tls='||ssl||' cipher='||coalesce(cipher,'-') from pg_stat_ssl where pid=pg_backend_pid()"
  ok "A1 connexion TLS acceptee"

  echo "=== A2 FAITS : que peut-on faire au superutilisateur cree par initdb ($SU, oid 10) ? ==="
  suro "CREATE ROLE other_admin LOGIN SUPERUSER"
  echo "[A2a $SU se retire SUPERUSER lui-meme]        $(suro "ALTER ROLE $SU NOSUPERUSER" | tr '\n' ' ')"
  echo "[A2b un autre superutilisateur le retrograde] $(other "ALTER ROLE $SU NOSUPERUSER" | tr '\n' ' ')"
  other "ALTER ROLE $SU SUPERUSER CREATEDB CREATEROLE" >/dev/null 2>&1      # repair if A2a/A2b had succeeded
  echo "[A2c $SU se renomme lui-meme]                 $(suro "ALTER ROLE $SU RENAME TO store_admin" | tr '\n' ' ')"
  OUT=$(other "ALTER ROLE $SU RENAME TO store_admin"); RC=$?
  if [ "$RC" -eq 0 ]; then
    SU=store_admin
    echo "[A2d un autre superutilisateur le renomme]   ACCEPTE -> oid 10 = $SU, super=$(q "select rolsuper from pg_roles where oid=10"), proprietaire des 2 bases"
    OUT=$(other "ALTER ROLE store_admin RENAME TO unified_store"); RC=$?
    SU=unified_store
    [ "$RC" -eq 0 ] && echo "    -> renomme en retour par l'autre superutilisateur" || echo "    -> retour impossible : $OUT"
  else
    echo "[A2d un autre superutilisateur le renomme]   $(printf '%s' "$OUT" | tr '\n' ' ')"
  fi
  if [ "$(other "select rolname||' '||rolsuper::text from pg_roles where oid=10")" != "unified_store true" ]; then
    echo "!! ETAT INATTENDU apres A2 - arret ($(other "select rolname||' '||rolsuper from pg_roles where oid=10"))"; exit 3
  fi
  roles

  echo "=== A3 design teste ==="
  PGPASSWORD="$PW_BOOT" psql "host=$IP dbname=unified_store user=unified_store sslmode=require" -X -q -At \
    -c "select pg_sleep(25)" >/dev/null 2>&1 &      # a session opened BEFORE the switch, as the bootstrap role
  OLDPID=$!
  sleep 1
  if other "ALTER ROLE $SU RENAME TO store_admin" >/dev/null 2>&1 && [ "$(other "select rolname from pg_roles where oid=10")" = store_admin ]; then
    DESIGN=rename
    SU=store_admin
    echo "DESIGN=rename : le compte d'administration (oid 10) est renomme unified_store -> store_admin par un superutilisateur temporaire (other_admin) ;"
    suro "CREATE ROLE unified_store LOGIN PASSWORD '$PW_FLEET' NOSUPERUSER NOCREATEDB NOCREATEROLE" && echo "un NOUVEAU role de flotte unified_store, non superutilisateur, porte le meme nom qu'avant (aucun changement d'URL sur les 9 sieges)"
    suro "GRANT CREATE ON SCHEMA public TO unified_store"
    FLEET_USER=unified_store
    echo "sessions ouvertes AVANT le basculement, desormais portees par le nom d'admin (droits admin conserves) : $(q "select count(*) from pg_stat_activity where usename='store_admin' and pid<>pg_backend_pid() and backend_type='client backend'")"
    echo "fermees par l'administrateur : $(suro "select count(*) from pg_stat_activity where pg_terminate_backend(pid) and usename='store_admin' and pid<>pg_backend_pid() and backend_type='client backend'")"
    wait "$OLDPID" 2>/dev/null; echo "la session d'avant a ete terminee par le serveur (code psql=$?)"
  else
    DESIGN=newrole
    kill "$OLDPID" 2>/dev/null; wait "$OLDPID" 2>/dev/null
    echo "DESIGN=newrole : renommage impossible ; nouveau role de flotte (changement d'identifiants sur les 9 sieges)"
    suro "CREATE ROLE store_fleet LOGIN PASSWORD '$PW_FLEET' NOSUPERUSER NOCREATEDB NOCREATEROLE" && echo "role store_fleet cree"
    suro "GRANT CREATE ON SCHEMA public TO store_fleet"
    FLEET_USER=store_fleet
  fi
  roles; dbs
  OUT=$(PGPASSWORD="$PW_FLEET" psql "host=$IP dbname=unified_store user=$FLEET_USER sslmode=require" \
        -X -q -v ON_ERROR_STOP=1 -f "$MIG" 2>&1); RC=$?
  ok "A3a migration 001 rejouee PAR le role de flotte, sur TLS"
  run "$FLEET_USER" "$PW_FLEET" require "select string_agg(tablename, ',' order by tablename) from pg_tables where schemaname='public'"
  ok "A3b tables creees"
  suro "CREATE TABLE pre_existing(id int primary key, note text)"
  suro "ALTER TABLE pre_existing OWNER TO $FLEET_USER" && echo "table preexistante (creee par l'admin) transferee au role de flotte"
  owners
  fleet_dml_and_escalation

  echo "=== A6 hostssl : la regle 7 passe de host a hostssl, rechargement SANS arret ==="
  run "$FLEET_USER" "$PW_FLEET" disable "select 'tls='||ssl from pg_stat_ssl where pid=pg_backend_pid()"
  ok "A6a avant : connexion SANS TLS acceptee (etat de la prod aujourd'hui)"
  sed -i -E 's/^[[:space:]]*host[[:space:]]+all[[:space:]]+all[[:space:]]+all[[:space:]]+(scram-sha-256|md5)[[:space:]]*$/hostssl all all all \1/' "$PGDATA/pg_hba.conf"
  suro "select pg_reload_conf()" >/dev/null
  hba7
  run "$FLEET_USER" "$PW_FLEET" disable "select 1";                                     deny "A6b connexion SANS TLS desormais refusee"
  run "$FLEET_USER" "$PW_FLEET" require "select 'tls='||ssl from pg_stat_ssl where pid=pg_backend_pid()"
  ok "A6c connexion TLS acceptee"
  run "$FLEET_USER" "wrong_password" require "select 1";                                deny "A6d mot de passe faux refuse"
  run "$SU" "$PW_BOOT" require "select 'admin='||current_user||' super='||rolsuper from pg_roles where rolname=current_user"
  ok "A6e connexion du compte d'administration sur TLS"
  run "$SU" "$PW_BOOT" disable "select 1";                                              deny "A6f admin sans TLS refuse aussi"

  echo "=== A7 journal des connexions, borne (logging_collector exige un redemarrage : fait par l'hote) ==="
  suro "ALTER SYSTEM SET logging_collector = on"
  suro "ALTER SYSTEM SET log_connections = on"
  suro "ALTER SYSTEM SET log_disconnections = on"
  suro "ALTER SYSTEM SET log_line_prefix = '%m [%p] %u@%d app=%a '"
  suro "ALTER SYSTEM SET log_filename = 'postgresql-%a.log'"
  suro "ALTER SYSTEM SET log_truncate_on_rotation = on"
  suro "ALTER SYSTEM SET log_rotation_age = '1d'"
  suro "ALTER SYSTEM SET log_rotation_size = '50MB'"
  printf 'DESIGN=%s\nFLEET_USER=%s\n' "$DESIGN" "$FLEET_USER" > "$PGDATA/dryrun_state"
  echo "PHASE_A_DONE design=$DESIGN pass=$PASS fail=$FAIL"
  exit 0
fi

if [ "$PHASE" = B ]; then
  SU=$(q "select rolname from pg_roles where oid=10")
  [ -f "$PGDATA/dryrun_state" ] && . "$PGDATA/dryrun_state"
  echo "=== B1 apres redemarrage (design=$DESIGN, admin=$SU, fleet=$FLEET_USER) : journal des connexions avec nom du siege ==="
  for kv in logging_collector log_connections log_disconnections log_filename log_truncate_on_rotation log_rotation_age log_rotation_size; do
    printf '%s=%s; ' "$kv" "$(q "select setting||coalesce(unit,'') from pg_settings where name='$kv'")"
  done; echo
  runapp "$FLEET_USER" "$PW_FLEET" require "myia-po-2024:roo-extensions" "select 1";      ok "B1a connexion TLS, siege nomme"
  runapp "$FLEET_USER" "$PW_FLEET" require "myia-web1" "select 1";                        ok "B1b connexion TLS, siege nomme"
  runapp "$FLEET_USER" "$PW_FLEET" require "" "select 1";                                 ok "B1c connexion TLS, sans nom"
  runapp "$SU" "$PW_BOOT" require "myia-ai-01:postgres" "select 1";                       ok "B1d connexion admin, siege nomme"
  run "$FLEET_USER" "$PW_FLEET" disable "select 1";                                       deny "B1e sans TLS, toujours refuse"
  run "$FLEET_USER" "wrong_password" require "select 1";                                  deny "B1f mot de passe faux, toujours refuse"
  sleep 2
  LOG=$(ls "$PGDATA"/log/postgresql-*.log 2>/dev/null | tail -n 1)
  echo "fichier journal : ${LOG#$PGDATA/} ($(wc -l < "$LOG") lignes)"
  grep -E 'connection (received|authorized)|disconnection' "$LOG" | tail -n 10 | sed -E 's/^[0-9-]+ [0-9:.]+ [A-Z]+ [0-9]+ //' | cut -c1-200
  echo "ligne de refus hba la plus recente :"
  grep 'no pg_hba.conf entry' "$LOG" | tail -n 1 | cut -c1-220
  echo "--- chaine sauvegarde : dump fait par la FLOTTE (A4g), restauration par l'ADMINISTRATEUR ---"
  dbs; owners
  suro "CREATE DATABASE drill_restore"
  OUT=$(PGPASSWORD="$PW_BOOT" pg_restore --dbname="host=$IP dbname=drill_restore user=$SU sslmode=require" /var/tmp/dry/fleet.dump 2>&1); RC=$?
  ok "B1g pg_restore du dump de la flotte par le compte d'administration"
  OUT=$(PGPASSWORD="$PW_BOOT" psql "host=$IP dbname=drill_restore user=$SU sslmode=require" -X -q -At -c "select 'conversations='||(select count(*) from conversations)||' proprietaire='||(select pg_get_userbyid(relowner) from pg_class where relname='conversations')" 2>&1); RC=$?
  ok "B1h contenu restitue, proprietaire des tables"
  suro "DROP DATABASE drill_restore" && echo "base de drill supprimee"

  echo "=== B2 retour arriere rejoue (design=$DESIGN) : on doit retrouver l'etat initial ==="
  suro "DROP TABLE pre_existing"
  if [ "$DESIGN" = rename ]; then
    suro "REASSIGN OWNED BY unified_store TO store_admin"                                 && echo "propriete des objets rendue au compte d'administration"
    suro "REVOKE CREATE ON SCHEMA public FROM unified_store"
    suro "DROP ROLE unified_store"                                                        && echo "role de flotte unified_store supprime (il ne possedait plus rien)"
    other "ALTER ROLE store_admin RENAME TO unified_store"                                && echo "compte d'administration renomme en retour unified_store (par l'autre superutilisateur)"
    SU=unified_store
  else
    suro "REASSIGN OWNED BY store_fleet TO $SU"                                           && echo "propriete des objets rendue au compte d'administration"
    suro "REVOKE CREATE ON SCHEMA public FROM store_fleet"
    suro "DROP ROLE store_fleet"                                                          && echo "role store_fleet supprime (il ne possedait plus rien)"
  fi
  suro "DROP ROLE other_admin" && echo "superutilisateur temporaire other_admin supprime"
  suro "DROP TABLE messages; DROP TABLE conversations"
  suro "ALTER SYSTEM RESET ALL"
  sed -i -E 's/^[[:space:]]*hostssl([[:space:]]+all[[:space:]]+all[[:space:]]+all[[:space:]]+)/host\1/' "$PGDATA/pg_hba.conf"
  suro "select pg_reload_conf()" >/dev/null
  rm -f "$PGDATA/dryrun_state"
  roles; dbs; hba7; owners
  run unified_store "$PW_BOOT" disable "select 'tls='||ssl from pg_stat_ssl where pid=pg_backend_pid()"
  ok "B2a sans TLS de nouveau accepte (etat initial du conteneur neuf : ssl revient a off apres RESET ALL)"
  run unified_store "$PW_FLEET" disable "select 1";                                        deny "B2b l'identifiant de FLOTTE n'ouvre plus le compte unified_store"
  echo "PHASE_B_DONE design=$DESIGN pass=$PASS fail=$FAIL"
  exit 0
fi

echo "usage: dryrun_5072.sh A|B"; exit 2
