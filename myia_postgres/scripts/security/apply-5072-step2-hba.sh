#!/usr/bin/env bash
# #5072 option (b), phase 1 - cap the TCP surface of the store to least-privilege roles.
#
#   bash myia_postgres/scripts/security/apply-5072-step2-hba.sh --check      --container NAME
#   bash myia_postgres/scripts/security/apply-5072-step2-hba.sh --apply      --container NAME [--allow-role NAME]... [--drop-role NAME]... [--allow-production]
#   bash myia_postgres/scripts/security/apply-5072-step2-hba.sh --rollback   --container NAME [--allow-production]
#   bash myia_postgres/scripts/security/apply-5072-step2-hba.sh --rollback-all --container NAME [--allow-production]
#
#   --check        (default) READ-ONLY: the rules in force, the access list, the list that an
#                  --apply WOULD write (the same --allow-role / --drop-role are accepted here),
#                  the backups, and the measured consequences - including what would carry an
#                  --apply (the BEFORE proofs are taken, they open nothing durable). Writes
#                  nothing. It reads the administration password for the loopback proof only
#                  (on production: from myia_postgres/.env, to the production container only,
#                  on stdin).
#   --apply        first time: installs the cap with the access list. Afterwards: UPDATES the
#                  access list (--allow-role adds a role, --drop-role removes one), takes a new
#                  backup, reloads (no restart), then PROVES the result. If a proof fails, the
#                  previous file is restored, the server reloaded, and the exit code says so.
#                  When the list is already the one asked for, nothing is written and the
#                  proofs are taken anyway (the state is proven, not asserted).
#   --rollback     undoes the last change still in force: restores the NEWEST backup that
#                  differs from the file in force and is a sound file (see "rollbacks" below). A
#                  backup of the cap is preferred; a backup of the file BEFORE the cap is also
#                  restorable (it is the file the container had), and the line says which one is
#                  chosen. Refused when the cap is not installed (to install it again: --apply);
#                  says NOTHING TO UNDO when no backup qualifies. It never steps back further
#                  than one change.
#   --rollback-all removes the cap entirely: restores the OLDEST backup (the file before any
#                  change of this script) and says whether it equals the reference
#                  myia_postgres/security/pg_hba.conf.pristine.
#   --allow-role / --drop-role   repeatable. A role must EXIST, be a LOGIN and not a superuser
#                  to enter the list: create it first (create-seat-role.sh --list-in-hba does
#                  both in one run).
#   --sessions-remain   the shared role unified_store LEAVES the list while sessions of it are
#                  still open over TCP. Without this flag such an --apply is REFUSED and the
#                  sessions are listed: the shared role is what the 9 seats connect with, and
#                  each of them must have switched to its own role first (the last gesture of
#                  the plan). With the flag the cut is taken as it is.
#   --probe-role NAME            a role of the new list whose password is in the environment
#                  variable PG_PROBE_PASSWORD: it is then proven over TCP like the shared role.
#                  Without it, a nominative role on the list is not proven by this script.
#   --allow-production           REQUIRED for --apply, --rollback and --rollback-all on the
#                  container postgres_production: each of them changes who can open the store
#                  from the network.
#   --host-port N                the published port (5433 on production).
#   --env-file PATH              where the administration password is read (STORE_ADMIN_PASSWORD),
#                  for the loopback proof. PG_ADMIN_PASSWORD takes precedence (a rehearsal).
#
# What the cap is (pg_hba.conf), in the order the server reads them (first match wins):
#   +  host unified_store store_admin   127.0.0.1/32   scram-sha-256
#      (the administration role still proves its password, from inside the container only)
#   +  host unified_store <access list> all            scram-sha-256
#      (the roles allowed on the public surface, comma-separated)
#   =  the socket and loopback rules of the image       (unchanged)
#   +  host  all all all reject                          (everything else is refused)
#   -  host  all all all scram-sha-256                   (removed: any role, any database, anywhere)
#
# Measurements that drive this shape (throwaway container, 2026-12-11):
#   1. pg_hba does NOT apply the group membership: a role that is a MEMBER of store_fleet is
#      refused by a rule naming store_fleet. The roles must be named one by one - a
#      comma-separated list is accepted. The group role still carries the PRIVILEGES (that part
#      works through membership): privileges and access list are two things to maintain.
#   2. The columns are TYPE DATABASE USER ADDRESS METHOD: the role in the DATABASE column
#      matches nothing.
#   3. The Docker publish rule masks the client address: every session arrives from the bridge
#      gateway, so pg_hba cannot tell a seat on the local network from a client on the Internet.
#      This cap removes from the public port everything that is not the store's own
#      least-privilege roles; closing the public path itself is a network-layer action
#      (Freebox NAT -> myia-po-2023:IISManagement) and is NOT done here.
#
# Two defects of the first version, found by reading before any production use (2026-12-11):
#   - it REFUSED every change once the marker was in place, so a seat could never be added to
#     the access list: the update mode below is what makes the plan executable;
#   - the rollback read the exit status of `sed`, not of the copy: a failed restore would have
#     been announced as a success. Every status is read where the command runs now.
# A proof taken before the server has reloaded measures the PREVIOUS rules: the reload is
# waited for (pg_conf_load_time changes) before any proof.
#
# What is compared before and after: a role of the new list whose password is known here (the
# shared role, --probe-role). At least one such role must open the store BEFORE the change,
# otherwise the change is refused. One case has no such role: no role of the list has a known
# password (the shared role has left the list - the last step of the plan - and the seats keep
# theirs). The comparison is then carried by a role whose password IS known here and that the
# list REFUSES: the probe role (a seat being created), or the shared role. BEFORE it is refused
# by the access list (which proves the public port answers), and on a failed proof it must be
# refused by the list again - for a seat being created, AFTER it opens the store. Without this,
# no seat could ever be added, and no role taken off the list, once the shared role has left it
# (found by reading, 2026-12-11).
#
# Interlocks:
#   --allow-production   every writing mode on the container postgres_production.
#   the PRODUCTION administration password (myia_postgres/.env) is read for the production
#   container only: on any other container the loopback proof is SKIPPED, unless a rehearsal
#   names its own env file (--env-file) or its own value (PG_ADMIN_PASSWORD). On production
#   that proof is never skipped: a missing administration password there is a FAILED proof.
#   a role that LEAVES the access list while it holds sessions over TCP: the --apply is
#   REFUSED and the sessions are listed (--sessions-remain takes the cut as it is). The shared
#   role is what the 9 seats connect with: the last gesture of the plan is refused until each
#   of them has its own role.
#
# No secret is printed, put on a command line, or written inside the container. A password
# reaches the container on stdin. The negative proofs need no password: pg_hba decides before
# the authentication, so a rejected connection is refused whatever the credentials are.
#
# exit 0 = check done, or the change is applied and proven, or the rollback is done
#      1 = --check only: an --apply with this access list would be refused (the lines say why)
#      2 = usage
#      3 = refused (precondition, interlock, or the guard on a role that leaves the list while
#          it still holds sessions over TCP): nothing was written
#      4 = a proof failed: a change written by this run was ROLLED BACK - or nothing was written
#          by this run and the state found does not prove
#      5 = the change failed and the rollback ALSO failed: a human is needed
set -uo pipefail
export MSYS_NO_PATHCONV=1      # Git Bash would rewrite container paths into Windows paths

# The script's own directory, absolute, whatever the launch directory is: "cygpath -m ." returns
# "." on this host, i.e. the launch directory (measured 2026-12-11).
abs_dir() { if command -v cygpath >/dev/null 2>&1; then cygpath -am "$1"; else (cd "$1" && pwd); fi; }
HERE="$(abs_dir "$(dirname "$0")")"                       # .../myia_postgres/scripts/security
APP_ROOT="$(dirname "$(dirname "$HERE")")"                 # .../myia_postgres
REPO_ROOT="$(dirname "$APP_ROOT")"                         # the repository root
[ -f "$REPO_ROOT/myia_postgres/scripts/security/apply-5072-step2-hba.sh" ] || { echo "REFUSED | the repository root was not resolved from this script's location (got '$REPO_ROOT')"; exit 3; }
case "$REPO_ROOT" in [A-Za-z]:/*|/*) ;; *) echo "REFUSED | the repository root is not an absolute path (got '$REPO_ROOT')"; exit 3;; esac   # "cygpath -am ." is absolute here, measured 2026-12-11: this makes another behaviour loud
MODE=check
CONTAINER=""
ALLOW_PROD=0
HOST_PORT=5433
ADD_ROLES=""
DROP_ROLES=""
PROBE_ROLE=""
SESSIONS_REMAIN=0
ENV_FILE="${PG_ENV_FILE:-$APP_ROOT/.env}"       # PG_ENV_FILE: the same choice, for a calling script
usage() { echo "usage: $0 [--check|--apply|--rollback|--rollback-all] --container NAME [--host-port N] [--allow-role NAME]... [--drop-role NAME]... [--probe-role NAME] [--sessions-remain] [--env-file PATH] [--allow-production]"; }
while [ $# -gt 0 ]; do
  case "$1" in
    --check)            MODE=check;;
    --apply)            MODE=apply;;
    --rollback)         MODE=rollback;;
    --rollback-all)     MODE=rollback-all;;
    --container)        CONTAINER="${2:-}"; shift;;
    --host-port)        HOST_PORT="${2:-}"; shift;;
    --allow-role)       ADD_ROLES="${ADD_ROLES:+$ADD_ROLES,}${2:-}"; shift;;
    --drop-role)        DROP_ROLES="${DROP_ROLES:+$DROP_ROLES,}${2:-}"; shift;;
    --probe-role)       PROBE_ROLE="${2:-}"; shift;;
    --sessions-remain)  SESSIONS_REMAIN=1;;
    --env-file)         ENV_FILE="${2:-}"; shift;;
    --allow-production) ALLOW_PROD=1;;
    *) usage; exit 2;;
  esac
  shift
done
[ -n "$CONTAINER" ] || { echo "REFUSED | --container is mandatory: a rehearsal must name its container explicitly"; exit 2; }

# ---- interlock ---------------------------------------------------------------------------------
# Production is the container that serves 9 machines. Every writing mode changes who can open
# the store from the network - in one direction or the other - and must say so.
if [ "$MODE" != "check" ] && [ "$CONTAINER" = "postgres_production" ] && [ "$ALLOW_PROD" -ne 1 ]; then
  echo "REFUSED | $MODE on postgres_production needs --allow-production (it changes who can open the store from the network)"
  exit 3
fi
# Interlock 2 (the same as the step 1 launcher, second review finding 8): the PRODUCTION
# administration password goes into the production container only.
ENV_EXPLICIT=0; [ "$ENV_FILE" != "$APP_ROOT/.env" ] && ENV_EXPLICIT=1
ADMIN_PW_OK=1
if [ "$CONTAINER" != "postgres_production" ] && [ "$ENV_EXPLICIT" != "1" ] && [ -z "${PG_ADMIN_PASSWORD:-}" ]; then
  ADMIN_PW_OK=0
  echo "INFO | the production administration password is not passed to $CONTAINER: the loopback proof will be skipped (a rehearsal names its env file: --env-file PATH)"
fi
if [ "$CONTAINER" = "postgres_production" ] && [ "$ENV_EXPLICIT" = "1" ]; then
  echo "REFUSED | $CONTAINER with another env file than myia_postgres/.env: the production administration password would not be the one proven"
  exit 3
fi

WORK="$REPO_ROOT/.tmp/hba.$$"
mkdir -p "$WORK" || { echo "REFUSED | cannot create the working directory $WORK"; exit 3; }
cleanup() { rm -f "$WORK/current" "$WORK/new" "$WORK/keep" "$WORK/cand"; rmdir "$WORK" 2>/dev/null; }   # named files only
trap cleanup EXIT
HP=""

# ---- helpers ----------------------------------------------------------------------------------
sock_q() {   # one line, read over the LOCAL socket (the socket trusts: no password)
  docker exec "$CONTAINER" psql -X -q -At -v ON_ERROR_STOP=1 -h /var/run/postgresql -U store_admin -d postgres -c "$1" 2>&1
}
hba_path()   { docker exec "$CONTAINER" sh -c 'echo "$PGDATA/pg_hba.conf"' 2>/dev/null | tr -d '\r'; }
hba_rules()  { sock_q "select count(*)||' rules | '||coalesce(string_agg(line_number||':'||type||'/'||coalesce(array_to_string(database,','),'-')||'/'||coalesce(array_to_string(user_name,','),'-')||'/'||coalesce(address,'-')||'/'||auth_method,' ; ' order by line_number),'') from pg_hba_file_rules;"; }
hba_errors() { sock_q "select count(*) from pg_hba_file_rules where error is not null;"; }
role_shape() { sock_q "select coalesce((select 'role='||rolname||' super='||rolsuper||' login='||rolcanlogin from pg_roles where rolname='$1'),'absent')"; }

# Comma lists, without duplicates.
in_list()     { case ",$1," in *",$2,"*) return 0;; esac; return 1; }
list_add()    { in_list "$1" "$2" && { printf '%s' "$1"; return; }; printf '%s' "${1:+$1,}$2"; }
list_remove() { local out="" r; for r in ${1//,/ }; do [ "$r" = "$2" ] && continue; out="${out:+$out,}$r"; done; printf '%s' "$out"; }
valid_name()  { case "$1" in ""|*[!a-zA-Z0-9._-]*) return 1;; esac; return 0; }

# The access list of the cap rule in a file ($1); empty when the file carries no cap rule.
file_list() { grep -E '^host[[:space:]]+unified_store[[:space:]]+[^[:space:]]+[[:space:]]+all[[:space:]]+scram-sha-256' "$1" | head -n 1 | awk '{print $3}'; }
file_capped() { grep -q '#5072 (b) phase 1' "$1"; }

# A session over TCP. ROLE DB HOST PORT, the password from the CONTAINER's own environment
# (POSTGRES_PASSWORD = the shared role's password): it never leaves the container.
tcp_env() {
  docker exec "$CONTAINER" sh -c 'export PGPASSWORD="$POSTGRES_PASSWORD" PGCONNECT_TIMEOUT=8; psql -X -h "$3" -p "$4" -U "$1" -d "$2" -tAc "select 1" 2>&1' \
    sh "$1" "$2" "$3" "$4" 2>&1 | tr -d '\r' | head -n 2
}
# A session over TCP. ROLE DB HOST PORT PASSWORD: the password travels on stdin, never on a line.
# A delivery that comes back with "no password supplied" is a NO VERDICT, never a refusal and
# never a success: measured on 2026-12-11 (a container that had just started) some exec
# sessions delivered no stdin for a VALID password, and the same calls worked on retry - the
# rotation script already retried there, this script did not (third review, finding 3).
# Measured on 2026-12-12 on a quiet container: 0 in 300 deliveries - rare, but a retry is free.
tcp_pw() {
  local out try
  for try in 1 2 3; do
    out="$(printf '%s\n' "$5" | docker exec -i "$CONTAINER" sh -c \
      'IFS= read -r PGPASSWORD; export PGPASSWORD; PGCONNECT_TIMEOUT=8 psql -X -h "$1" -p "$2" -U "$3" -d "$4" -tAc "select 1" 2>&1' \
      sh "$3" "$4" "$1" "$2" | tr -d '\r' | head -n 2)"
    case "$out" in
      ''|*"no password supplied"*) [ "$try" -eq 3 ] && { echo "NO-VERDICT | the password was not delivered on 3 attempts (neither accepted nor refused)"; return 0; }; sleep 1;;
      *) printf '%s\n' "$out"; return 0;;
    esac
  done
}
# attempt ROLE DB : the public port, with the password this script KNOWS for that role.
# Prints the server's answer, or NO-VERDICT when no password is known for the role.
attempt() {
  if [ "$1" = "$PROBE_ROLE" ] && [ -n "${PG_PROBE_PASSWORD:-}" ]; then tcp_pw "$1" "$2" host.docker.internal "$HOST_PORT" "$PG_PROBE_PASSWORD"
  elif [ "$1" = unified_store ]; then tcp_env "$1" "$2" host.docker.internal "$HOST_PORT"
  else echo "NO-VERDICT | no password is known for $1: its own session is not proven here"; fi
}
password_known() {
  { [ "$1" = "$PROBE_ROLE" ] && [ -n "${PG_PROBE_PASSWORD:-}" ]; } || [ "$1" = unified_store ]
}
works()    { [ "$(printf '%s\n' "$1" | head -n 1)" = "1" ]; }
rejected() { printf '%s\n' "$1" | grep -qE 'no pg_hba.conf entry|rejects connection'; }

ADMIN_LINE='^STORE_ADMIN_PASSWORD=[0-9a-f]{64}$'
admin_password() {
  if [ -n "${PG_ADMIN_PASSWORD:-}" ]; then printf '%s' "$PG_ADMIN_PASSWORD"; return 0; fi
  [ "$ADMIN_PW_OK" = "1" ] || return 1
  [ -f "$ENV_FILE" ] || return 1
  grep -E "$ADMIN_LINE" "$ENV_FILE" | head -n 1 | cut -d= -f2- | tr -d '\r'
}

# The administration role proves its password over TCP from inside the container (loopback).
# Prints the verdict, never the password.
admin_loopback() {
  local pw
  pw="$(admin_password)" || { echo "NO-VERDICT | no administration password available"; return; }
  [ -n "$pw" ] || { echo "NO-VERDICT | the administration password is empty"; return; }
  printf '%s\n' "$(tcp_pw store_admin unified_store 127.0.0.1 5432 "$pw" | head -n 1)"
}

reload_wait() {   # the proofs measure the LOADED rules: wait until the server has reloaded
  local t0 i t1
  t0="$(sock_q "select pg_conf_load_time()")"
  sock_q "select pg_reload_conf();" >/dev/null
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    sleep 0.5
    t1="$(sock_q "select pg_conf_load_time()")"
    if [ -n "$t1" ] && [ "$t1" != "$t0" ]; then echo "INFO | configuration reloaded (pg_conf_load_time changed)"; return 0; fi
  done
  echo "WARN | the reload was not seen within 10 s: the proofs below may measure the previous rules"
  return 1
}

sha_file()      { docker exec "$CONTAINER" sha256sum "$1" 2>/dev/null | cut -d' ' -f1 | tr -d '\r'; }

# The sessions a role holds over TCP (the socket sessions of the script itself have no client
# address and are not counted). A role that leaves the access list while such sessions are open
# keeps them until they end - and is refused at their next connection: that is the cut.
role_sessions() { sock_q "select count(*) from pg_stat_activity where usename='$1' and backend_type='client backend' and client_addr is not null and pid<>pg_backend_pid()"; }
role_sessions_list() { sock_q "select coalesce(string_agg(coalesce(nullif(application_name,''),'-')||' since '||to_char(backend_start,'YYYY-MM-DD HH24:MI')||'UTC '||coalesce(state,'?')||case when (select ssl from pg_stat_ssl s where s.pid=a.pid) then ' tls' else '' end, ' ; ' order by backend_start),'none') from pg_stat_activity a where usename='$1' and backend_type='client backend' and client_addr is not null and pid<>pg_backend_pid()" | cut -c1-400; }

# Copies a file from the host ($1) over the configuration file ($HP), inside the container, by
# an atomic rename. Nothing goes through docker cp: MSYS rewrites a container path into a
# Windows path (measured 2026-12-11), and a `docker exec` without -i can deliver no stdin at all.
put_file() {
  docker exec -i -u postgres "$CONTAINER" sh -c \
    'cat > "$1.tmp-5072" && chmod 600 "$1.tmp-5072" && mv -f "$1.tmp-5072" "$1"; rc=$?; rm -f "$1.tmp-5072"; exit $rc' sh "$HP" < "$1" >/dev/null 2>&1
}
restore_backup() {   # $1 = backup, inside the container -> 0 = restored, byte-identical, reloaded, parsing
  docker exec -u postgres "$CONTAINER" sh -c \
    'cp -p "$1" "$2.tmp-5072" && chmod 600 "$2.tmp-5072" && mv -f "$2.tmp-5072" "$2"; rc=$?; rm -f "$2.tmp-5072"; exit $rc' sh "$1" "$HP" >/dev/null 2>&1 \
    || { echo "FAIL | the backup $1 could not be restored"; return 1; }
  local a b
  a="$(sha_file "$1")"; b="$(sha_file "$HP")"
  [ -n "$a" ] && [ "$a" = "$b" ] || { echo "FAIL | the restored file is not byte-identical to $1"; return 1; }
  # The proofs below measure the LOADED rules: a restore whose reload was not seen is not a
  # restore (found by reading, 2026-12-11: the status of the wait was discarded here).
  reload_wait >/dev/null || { echo "FAIL | the server did not reload the restored file within 10 s"; return 1; }
  [ "$(hba_errors)" = "0" ] || { echo "FAIL | the restored file does not parse"; return 1; }
  return 0
}

# The TCP rules of file $1 that would stay OPEN: every rule that is not loopback-only, not a
# reject, and not one of the two rules of the cap ($2 = the access list it must carry).
open_rules() {
  awk -v list="$2" '
    /^(host|hostssl|hostnossl|hostgssenc|hostnogssenc)[ \t]/ {
      type=$1; db=$2; user=$3; addr=$4; method=$NF;
      if (method == "reject") next;
      if (addr == "127.0.0.1/32" || addr == "::1/128") next;
      if (type == "host" && db == "unified_store" && addr == "all" && method == "scram-sha-256" && user == list) next;
      print
    }' "$1"
}

# Builds the new file in $WORK/new from the current one ($1), the access list ($2) and a note ($3).
build_new() {
  grep -v -E '^# #5072 \(b\) phase 1|^# (Added|Updated) [0-9]{4}-[0-9]{2}-[0-9]{2}|^# Columns: TYPE DATABASE USER ADDRESS METHOD' "$1" \
    | grep -v -E '^host[[:space:]]+unified_store[[:space:]]+store_admin[[:space:]]' \
    | grep -v -E '^host[[:space:]]+unified_store[[:space:]]+[^[:space:]]+[[:space:]]+all[[:space:]]+scram-sha-256' \
    | grep -v -E '^host[[:space:]]+(all|sameuser|samerole)[[:space:]]+all[[:space:]]+all[[:space:]]+' \
    | grep -E '^(host|local|hostssl|hostnossl|hostgssenc|hostnogssenc)[[:space:]]' > "$WORK/keep" || true
  {
    echo ''
    echo '# #5072 (b) phase 1 - the public TCP surface serves the roles of the access list only (the least-privilege roles of the store).'
    echo "$3"
    echo '# Columns: TYPE DATABASE USER ADDRESS METHOD. First match wins: the two rules below come first.'
    echo 'host    unified_store   store_admin    127.0.0.1/32    scram-sha-256'
    echo "host    unified_store   $2   all             scram-sha-256"
    cat "$WORK/keep"
    echo 'host    all             all             all             reject'
  } > "$WORK/new"
}

# ---- preconditions (read-only) ----------------------------------------------------------------
[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" = "true" ] || { echo "REFUSED | container $CONTAINER is not running"; exit 3; }
HP="$(hba_path)"; [ -n "$HP" ] || { echo "REFUSED | pg_hba.conf not found in $CONTAINER"; exit 3; }
docker exec "$CONTAINER" cat "$HP" > "$WORK/current" 2>/dev/null && [ -s "$WORK/current" ] || { echo "REFUSED | the current pg_hba.conf could not be read"; exit 3; }
[ "$(sock_q "select count(*) from pg_database where datname='unified_store'")" = "1" ] || { echo "REFUSED | the unified_store database is absent"; exit 3; }
adm="$(role_shape store_admin)"
case "$adm" in "role=store_admin super=true login=true"*) ;; *) echo "REFUSED | the administration role must be a login superuser (got: $adm)"; exit 3;; esac

CAPPED=0; file_capped "$WORK/current" && CAPPED=1
CUR_LIST="$(file_list "$WORK/current")"
[ "$CAPPED" = "1" ] || CUR_LIST="unified_store"      # before the cap, every role is on the surface

# ---- the access list an --apply would write ----------------------------------------------------
NEW_LIST="$CUR_LIST"
for r in $(printf '%s' "$ADD_ROLES" | tr ',' ' '); do
  valid_name "$r" || { echo "REFUSED | '$r' is not a role name this script can write in pg_hba (letters, digits, dot, dash, underscore)"; exit 3; }
  NEW_LIST="$(list_add "$NEW_LIST" "$r")"
done
for r in $(printf '%s' "$DROP_ROLES" | tr ',' ' '); do
  valid_name "$r" || { echo "REFUSED | '$r' is not a role name (letters, digits, dot, dash, underscore)"; exit 3; }
  in_list "$CUR_LIST" "$r" || { echo "REFUSED | --drop-role $r: that role is not on the access list (which holds: $CUR_LIST)"; exit 3; }
  NEW_LIST="$(list_remove "$NEW_LIST" "$r")"
done
[ -n "$NEW_LIST" ] || { echo "REFUSED | the access list would be EMPTY: no role could open the store over TCP"; exit 3; }
in_list "$NEW_LIST" store_admin && { echo "REFUSED | the administration role must not be on the access list"; exit 3; }

# A role on the list must EXIST, be a LOGIN and not a superuser. A rule naming a role that does
# not exist lets nothing through (it is inert), and a rule naming a superuser would hand the
# public port the administration rights this whole work removes.
LIST_OK=1
for r in $(printf '%s' "$NEW_LIST" | tr ',' ' '); do
  valid_name "$r" || { echo "REFUSED | '$r' is not a role name this script can write in pg_hba (letters, digits, dot, dash, underscore): remove it with --drop-role"; LIST_OK=0; continue; }
  rp="$(role_shape "$r")"
  case "$rp" in
    "role=$r super=false login=true"*) ;;
    absent) echo "REFUSED | '$r' would be on the access list but does not exist: create it first, or remove it with --drop-role $r"; LIST_OK=0;;
    *) echo "REFUSED | '$r' would be on the access list but is not a non-superuser login ($rp)"; LIST_OK=0;;
  esac
done
[ "$LIST_OK" = "1" ] || {
  # An --apply cannot write a list that names a role which is absent or not a least-privilege
  # login. A ROLLBACK is not blocked by it (found by reading, 2026-12-11): it restores an older
  # file and leaves that list behind - and --rollback-all is the emergency way back.
  case "$MODE" in
    apply) exit 3;;
    rollback|rollback-all) echo "INFO | the CURRENT access list holds the role(s) refused above. A rollback restores an older file: it is not blocked by it.";;
    check) : ;;     # said with the report; the exit code is 1
  esac
}

# ---- what an --apply would find BEFORE writing it (measured, read-only) -------------------------
# The roles concerned by the change (on the list before, or after) whose password is known here.
# A role without one is on the list but is not proven here (create-seat-role.sh proves its own,
# through --probe-role). A role that LEAVES the list with its password given (--probe-role) is
# compared too: it works now, and must be refused after.
KNOWN=""
for r in $(printf '%s' "$CUR_LIST,$NEW_LIST" | tr ',' ' '); do password_known "$r" && KNOWN="$(list_add "$KNOWN" "$r")"; done
# The roles that LEAVE the list: what still connects with them is cut at its next connection.
LEAVING=""
for r in $(printf '%s' "$CUR_LIST" | tr ',' ' '); do in_list "$NEW_LIST" "$r" || LEAVING="$(list_add "$LEAVING" "$r")"; done
# The sessions of a role over TCP, once the short ones have ended (the proofs of this script
# open one for a fraction of a second).
settled_sessions() {
  local n
  n="$(role_sessions "$1")"; case "$n" in ''|*[!0-9]*) printf '%s' "$n"; return;; esac
  [ "$n" = "0" ] && { printf '0'; return; }
  sleep 2; role_sessions "$1"
}

# Before the change: a role that works now must work after it. At least one known role that is
# already on the surface must open the store now, otherwise there is nothing to compare with.
# The other carrier (see the header): a role whose password is known here is NOT on the list
# yet, and the list REFUSES it. That refusal comes from pg_hba, so it proves the public port
# answers. Candidates, in order: the probe role (a seat being created), then the shared role
# (once it has left the list: that is what carries a role taken off the list).
before_carrier() {   # sets BEFORE_OK, BEFORE_KIND, CARRIER
  BEFORE_OK=0; BEFORE_KIND=""; CARRIER=""
  local r c a b
  for r in $(printf '%s' "$KNOWN" | tr ',' ' '); do
    in_list "$CUR_LIST" "$r" || continue
    a="$(attempt "$r" unified_store)"
    if works "$a"; then BEFORE_OK=1; BEFORE_KIND=role; echo "BEFORE | $r opens the store over TCP"
    else echo "BEFORE | $r does NOT open the store over TCP: $(printf '%s\n' "$a" | head -n 1 | cut -c1-150)"; fi
  done
  if [ "$BEFORE_OK" != "1" ] && [ "$CAPPED" = "1" ]; then
    for c in "$PROBE_ROLE" unified_store; do
      { [ -n "$c" ] && password_known "$c"; } || continue
      in_list "$CUR_LIST" "$c" && continue
      b="$(attempt "$c" unified_store)"
      if rejected "$b"; then BEFORE_OK=1; BEFORE_KIND=list; CARRIER="$c"; echo "BEFORE | the public port answers: $c is refused by the access list, as expected while it is not on it"; break
      else echo "BEFORE | $c is neither refused by the access list nor opening the store: $(printf '%s\n' "$b" | head -n 1 | cut -c1-150)"; fi
    done
  fi
}

# ---- --check: read-only ------------------------------------------------------------------------
# Exit 1 when an --apply with this access list would be REFUSED: the list itself (a role that
# does not exist or is not a least-privilege login), nothing to compare with BEFORE the change,
# or a role that leaves the list while it still holds sessions (third review, finding 14: the
# exit code said "possible" for runs that were refused).
if [ "$MODE" = "check" ]; then
  echo "=== CHECK | container $CONTAINER | $HP"
  echo "--- rules in force, as the file holds them (pg_hba_file_rules)"
  hba_rules | sed 's/^/  /'
  echo "  parse errors: $(hba_errors)"
  echo "--- the cap"
  if [ "$CAPPED" = "1" ]; then echo "  installed      : yes"; echo "  access list    : $CUR_LIST"
  else echo "  installed      : NO - every role is on the public surface"; fi
  WOULD_REFUSE=0
  if [ -n "$ADD_ROLES$DROP_ROLES" ] || [ "$CAPPED" != "1" ]; then
    echo "  --apply would write the access list: $NEW_LIST"
    if [ "$LIST_OK" = "1" ]; then
      before_carrier
      if [ "$BEFORE_OK" = "1" ]; then
        if [ "$BEFORE_KIND" = "list" ]; then echo "  an --apply would be CARRIED: the public port answers ($CARRIER is refused by the access list, as before)"
        else echo "  an --apply would be CARRIED: a role that works now will be compared after"; fi
      else echo "WARN | an --apply would be REFUSED: nothing proves the public port BEFORE the change (roles with a known password: ${KNOWN:-none})"; WOULD_REFUSE=1; fi
    fi
    for r in $(printf '%s' "$LEAVING" | tr ',' ' '); do
      n="$(settled_sessions "$r")"
      case "$n" in
        0) echo "  $r leaves the list: it holds no session over TCP";;
        [0-9]*) if [ "$SESSIONS_REMAIN" = "1" ]; then echo "  $r leaves the list WITH $n session(s) open over TCP (--sessions-remain given): each is refused at its next connection"
                 else echo "WARN | an --apply would be REFUSED: $r leaves the list and holds $n session(s) open over TCP - find them first (--sessions-remain takes the cut as it is): $(role_sessions_list "$r")"; WOULD_REFUSE=1; fi;;
        *) echo "WARN | an --apply would be REFUSED: the sessions of $r could not be counted: $(printf '%s' "$n" | head -n 1 | cut -c1-120)"; WOULD_REFUSE=1;;
      esac
    done
  else
    echo "  --apply would change nothing (no --allow-role, no --drop-role): its proofs would be taken"
  fi
  echo "  backups in the container: $(docker exec "$CONTAINER" sh -c 'ls -1 "$PGDATA"/pg_hba.conf.bak-* 2>/dev/null | wc -l' | tr -d '\r ')"
  echo "--- measured consequences, now"
  echo "  shared role, store database, public port    : $(attempt unified_store unified_store | head -n 1)"
  echo "  shared role, 'postgres' database, public port: $(attempt unified_store postgres | head -n 1 | cut -c1-150)"
  echo "  administration role, public port, tried with the shared password: $(tcp_env store_admin unified_store host.docker.internal "$HOST_PORT" | head -n 1 | cut -c1-150)"
  echo "  administration role, its own password, from inside the container: $(admin_loopback | cut -c1-150)"
  echo "  local socket (administration, no password)  : $(sock_q "select 'socket-OK '||current_user" | head -n 1)"
  echo "  client addresses seen by the server         : $(sock_q "select coalesce(string_agg(distinct client_addr::text,','),'none') from pg_stat_activity where backend_type='client backend'")"
  echo "NOTE | the addresses are the Docker bridge gateway: the publish rule masks the origin,"
  echo "       so pg_hba cannot distinguish a local seat from an Internet client. (b) is not settled here."
  if [ "$LIST_OK" != "1" ]; then echo "WARN | an --apply with this access list would be REFUSED (see the REFUSED lines above). A rollback is not blocked by it."; WOULD_REFUSE=1; fi
  [ "$WOULD_REFUSE" = "0" ] || echo "CHECK | an --apply would be refused (exit 1)"
  exit "$WOULD_REFUSE"
fi

# ---- rollbacks ---------------------------------------------------------------------------------
# WHAT a --rollback restores is CHOSEN, not "the newest file" (third independent review,
# 2026-12-12, finding 2). A backup is taken before every write, and a write can be an UNDO:
#   - after a failed --apply the restored file EQUALS the newest backup: that backup is the
#     state in force, not a state to go back to - the change to undo is the one BEFORE it;
#   - an undo write (a role taken off the list) leaves behind a backup that still NAMES a role
#     that may no longer exist: restored, it would put an INERT entry on the access list, and
#     every later --apply would be refused until that entry is dropped by hand.
# So --rollback restores the NEWEST backup that differs from the file in force AND is sound:
# it carries the cap marker, its access-list rule names only roles that exist, can log in and
# are not superusers, and no rule of it would stay open to the network. A backup that does not
# qualify is skipped with a line that says why. --rollback-all restores the OLDEST backup
# whatever it is (the file before the cap: it leaves a rule open BY DESIGN), and says whether
# it is byte-identical to the reference myia_postgres/security/pg_hba.conf.pristine.
backups() { docker exec "$CONTAINER" sh -c 'ls -1 "$PGDATA"/pg_hba.conf.bak-* 2>/dev/null | sort -r' | tr -d '\r'; }
can_be_restored() {   # $1 = a backup file. Prints the file on stdout when it can serve a --rollback;
  local list r shape open          # the reason of every refusal goes to stderr
  local f="$1"
  docker exec "$CONTAINER" cat "$f" > "$WORK/cand" 2>/dev/null || { echo "SKIP | $f could not be read" >&2; return 1; }
  [ -s "$WORK/cand" ] || { echo "SKIP | $f is empty: not a file to restore (a copy that failed halfway leaves one)" >&2; return 1; }
  [ -n "$(sha_file "$HP")" ] && [ "$(sha_file "$f")" = "$(sha_file "$HP")" ] && { echo "SKIP | $f equals the file in force: the change it preceded is already undone" >&2; return 1; }
  if file_capped "$WORK/cand"; then
    # A state of the cap: the file it holds must name only roles that exist, can log in and are
    # not superusers, and must not leave a rule open to the network.
    list="$(file_list "$WORK/cand")"
    [ -n "$list" ] || { echo "SKIP | $f carries no access-list rule: not a state of the cap" >&2; return 1; }
    for r in $(printf '%s' "$list" | tr ',' ' '); do
      shape="$(role_shape "$r")"
      case "$shape" in
        "role=$r super=false login=true") ;;
        *) echo "SKIP | $f names '$r' on its access list, which is not a least-privilege login any more ($shape): restored, that entry would be inert" >&2; return 1;;
      esac
    done
    open="$(open_rules "$WORK/cand" "$list")"
    [ -z "$open" ] || { echo "SKIP | $f would leave a rule open to the network: $(printf '%s' "$open" | head -n 1)" >&2; return 1; }
    printf '%s' "$f"
    return 0
  fi
  # The file BEFORE the cap: it is the file the container had, and restoring it is exactly what
  # a rollback means. It is checked the way --rollback-all checks it: not empty, readable, and
  # different from the file in force (already checked above). The line says what it is.
  echo "INFO | $f does not carry the cap marker: it is the file the container had BEFORE the cap - restoring it removes the cap (the same thing --rollback-all does)" >&2
  printf '%s' "$f"
  return 0
}
if [ "$MODE" = "rollback" ] || [ "$MODE" = "rollback-all" ]; then
  [ "$CAPPED" = "1" ] || { echo "REFUSED | the cap is not installed on $CONTAINER: nothing to undo, nothing to remove. To install it: --apply (nothing was written)"; exit 3; }
  if [ "$MODE" = "rollback-all" ]; then
    bak="$(backups | tail -n 1)"
    [ -n "$bak" ] || { echo "REFUSED | no backup file was found in the container (pg_hba.conf.bak-*): the file before the cap is not there - a human must look (nothing was written)"; exit 3; }
    docker exec "$CONTAINER" cat "$bak" > "$WORK/cand" 2>/dev/null
    [ -s "$WORK/cand" ] || { echo "REFUSED | the oldest backup $bak is empty or unreadable: it will not be restored (nothing was written)"; exit 3; }
    pristine="$REPO_ROOT/myia_postgres/security/pg_hba.conf.pristine"
    if [ -f "$pristine" ]; then
      if [ "$(sha256sum "$pristine" | cut -d' ' -f1)" = "$(sha_file "$bak")" ]; then
        echo "INFO | the oldest backup is byte-identical to the reference myia_postgres/security/pg_hba.conf.pristine"
      else
        echo "INFO | the oldest backup differs from the reference myia_postgres/security/pg_hba.conf.pristine: it is still the file this container had before the cap (that is what a --rollback-all restores)"
      fi
    fi
  else
    bak=""
    for f in $(backups); do
      bak="$(can_be_restored "$f")" && break
      bak=""
    done
    [ -n "$bak" ] || { echo "NOTHING TO UNDO | every backup was skipped (the SKIP lines above say why): no change of this script is in force to undo, or the way back is --rollback-all (nothing was written)"; exit 0; }
  fi
  echo "RESTORE | $bak -> $HP"
  restore_backup "$bak" || { echo "ROLLBACK FAILED | a human must look at $HP"; exit 5; }
  docker exec "$CONTAINER" cat "$HP" > "$WORK/current" 2>/dev/null
  # A restore of the file BEFORE the cap removes the cap: the TCP surface goes back to the open
  # rule of the image, and every role of the store is reachable again. It is the way back, but it
  # is a notable consequence: it is said out loud, here and now (third independent review).
  if ! file_capped "$WORK/current"; then
    echo "WARN | the restored file does not carry the cap: the cap is REMOVED and the TCP surface goes back to the open rule of the image (every role of the store is reachable again). This is the way back from the #5072 (b) phase 1."
  fi
  # What the restored file holds: the cap and its list, or the open rule of the image.
  if file_capped "$WORK/current"; then AFTER_LIST="$(file_list "$WORK/current")"; AFTER="cap, access list: $AFTER_LIST"; else AFTER_LIST="unified_store"; AFTER="no cap - the open rule of the image"; fi
  echo "  restored state: $AFTER"
  echo "--- rules now in force, as the file holds them"; hba_rules | sed 's/^/  /'
  echo "  parse errors: $(hba_errors)"
  # What must work again after a rollback: every role of the restored list whose password is
  # known here (the shared role, and --probe-role when its password is given). A role without a
  # known password is named as NOT TAKEN: a rollback that proves nothing must be seen as such.
  rb_fail=0; rb_proven=0
  for r in $(printf '%s' "$AFTER_LIST" | tr ',' ' '); do
    if ! password_known "$r"; then echo "PROOF | NOT TAKEN | $r is on the restored list but no password is known here: its session is not proven (--probe-role)"; continue; fi
    a="$(attempt "$r" unified_store)"
    if works "$a"; then echo "PROOF | $r opens the store over TCP again"; rb_proven=1
    else echo "PROOF | FAIL | $r does not open the store over TCP: $(printf '%s\n' "$a" | head -n 1 | cut -c1-150)"; rb_fail=1; fi
  done
  if [ "$rb_proven" = "0" ] && [ "$rb_fail" = "0" ]; then echo "WARN | no role of the restored list was proven over TCP: no password is known here for any of them"; fi
  p="$(attempt unified_store postgres)"
  if file_capped "$WORK/current"; then
    if rejected "$p"; then echo "PROOF | the restored cap still refuses the 'postgres' database to the shared role"
    else echo "PROOF | FAIL | the shared role reaches the 'postgres' database over TCP: $(printf '%s\n' "$p" | head -n 1 | cut -c1-150)"; rb_fail=1; fi
    # The property the cap exists for: the administration role stays off the public port.
    a_tcp="$(tcp_env store_admin unified_store host.docker.internal "$HOST_PORT")"
    if rejected "$a_tcp"; then echo "PROOF | the restored cap still refuses the administration role over TCP"
    else echo "PROOF | FAIL | the administration role is reachable over TCP under the restored cap: $(printf '%s\n' "$a_tcp" | head -n 1 | cut -c1-150)"; rb_fail=1; fi
  else
    if works "$p"; then echo "PROOF | the open rule is back: the shared role reaches the 'postgres' database again"
    else echo "INFO | the shared role does not reach the 'postgres' database after the restore (not required)"; fi
  fi
  if [ "$rb_fail" -ne 0 ]; then echo "ROLLBACK INCOMPLETE | the file is restored, but a role does not open the store: look at $HP"; exit 5; fi
  echo "ROLLBACK | done on $CONTAINER at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  exit 0
fi

# ---- apply ------------------------------------------------------------------------------------
# "The list is already the one asked for" is a state to PROVE, not to assert (third independent
# review, 2026-12-12, finding 10): the proofs are taken whether or not this run writes.
WRITE=1
if [ "$CAPPED" = "1" ] && [ "$NEW_LIST" = "$CUR_LIST" ]; then
  echo "NOTHING TO DO | the access list is already: $CUR_LIST (nothing was written by this run). The proofs are taken anyway."
  WRITE=0
fi

if [ "$WRITE" = "1" ]; then
  # A role that leaves the list cuts what still connects with it, at its next connection (third
  # review, finding 7: a --drop-role of the shared role was the one gesture that could refuse
  # the 9 seats in one line). The sessions are measured and listed; --sessions-remain takes the
  # cut as it is, and says so.
  for r in $(printf '%s' "$LEAVING" | tr ',' ' '); do
    n="$(settled_sessions "$r")"
    case "$n" in
      0) ;;
      [0-9]*) if [ "$SESSIONS_REMAIN" != "1" ]; then
                 echo "REFUSED | --drop-role $r: that role holds $n session(s) open over TCP. Each would be refused at its next connection. Find them first; --sessions-remain takes the cut as it is (nothing was written)"
                 echo "REFUSED | sessions of $r: $(role_sessions_list "$r")"
                 exit 3
               fi
               echo "WARN | $r leaves the access list WITH $n session(s) open over TCP (--sessions-remain given): each is refused at its next connection";;
      *) echo "REFUSED | --drop-role $r: the sessions of that role could not be counted, so the cut cannot be measured: $(printf '%s' "$n" | head -n 1 | cut -c1-120) (nothing was written)"; exit 3;;
    esac
  done

  before_carrier
  [ "$BEFORE_OK" = "1" ] || { echo "REFUSED | nothing proves the public port BEFORE the change (roles with a known password: ${KNOWN:-none}) - nothing changed"; exit 3; }

  # The new rules go FIRST, before the loopback trust rules: pg_hba applies the FIRST rule that
  # matches, so the administration rule must come before "host all all 127.0.0.1/32 trust",
  # otherwise the administration role would never be asked for its password.
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  if [ "$CAPPED" = "1" ]; then note="# Updated ${stamp:0:4}-${stamp:4:2}-${stamp:6:2} by myia-ai-01:postgres. Previous content: pg_hba.conf.bak-$stamp"
  else note="# Added ${stamp:0:4}-${stamp:4:2}-${stamp:6:2} by myia-ai-01:postgres. Previous content: pg_hba.conf.bak-$stamp"; fi
  build_new "$WORK/current" "$NEW_LIST" "$note"
  grep -q '#5072 (b) phase 1' "$WORK/new" || { echo "STOP | the new file does not carry the marker - nothing was written"; exit 3; }
  grep -q '^host    unified_store   store_admin    127.0.0.1/32    scram-sha-256$' "$WORK/new" || { echo "STOP | the administration rule is missing from the new file - nothing was written"; exit 3; }
  grep -q "^host    unified_store   $NEW_LIST   all             scram-sha-256\$" "$WORK/new" || { echo "STOP | the access-list rule is missing from the new file - nothing was written"; exit 3; }

  # A rule that would stay open defeats the cap: refuse BEFORE writing anything.
  open="$(open_rules "$WORK/new" "$NEW_LIST")"
  [ -z "$open" ] || { echo "STOP | the new file would leave a rule open to the network - nothing was written:"; printf '%s\n' "$open" | sed 's/^/       /'; exit 3; }

  # The backup is never overwritten: two changes stamped with the same second would otherwise
  # replace the file-before-change by an already changed one. It is written aside under a name
  # the backups glob does not see, and renamed over its final name only once it is
  # byte-identical to the file it copies (third review, finding 16: a copy that failed halfway
  # used to leave a truncated file among the backups, and an empty file parses with 0 errors).
  docker exec -u postgres "$CONTAINER" sh -c \
    '[ -e "$2" ] && exit 3; cp -p "$1" "$3" || exit 4; chmod 600 "$3"; [ "$(sha256sum < "$1")" = "$(sha256sum < "$3")" ] || { rm -f "$3"; exit 5; }; mv -f "$3" "$2"' \
    sh "$HP" "$HP.bak-$stamp" "$HP.newbak-5072" \
    || { echo "STOP | the backup could not be taken (it already exists under that second, or the copy came out different) - the server still runs the old rules"; exit 3; }
  put_file "$WORK/new" || { echo "STOP | the new file could not be written - the server still runs the old rules"; exit 3; }
  if [ "$(sha256sum "$WORK/new" | cut -d' ' -f1)" != "$(sha_file "$HP")" ]; then
    echo "STOP | the file was not written as prepared - restoring the previous one"
    restore_backup "$HP.bak-$stamp" && { echo "ROLLED BACK | previous rules restored on $CONTAINER"; exit 4; }
    echo "ROLLBACK FAILED | a human must look at $HP"; exit 5
  fi
  # The proofs measure the LOADED rules: a reload that was not seen means the proofs below
  # would measure the previous ones - the header says the wait is honoured, so it is (third
  # review, finding 13: this status was discarded).
  if ! reload_wait; then
    echo "STOP | the reload was not seen within 10 s: the proofs would measure the previous rules - restoring the previous file"
    restore_backup "$HP.bak-$stamp" && { echo "ROLLED BACK | previous rules restored on $CONTAINER"; exit 4; }
    echo "ROLLBACK FAILED | a human must look at $HP"; exit 5
  fi
  errs="$(hba_errors)"
  if [ "$errs" != "0" ]; then
    echo "STOP | the new file does not parse ($errs errors): $(sock_q "select string_agg(line_number||': '||error,' | ') from pg_hba_file_rules where error is not null" | cut -c1-200)"
    echo "STOP | restoring the previous file"
    restore_backup "$HP.bak-$stamp" && { echo "ROLLED BACK | previous rules restored on $CONTAINER"; exit 4; }
    echo "ROLLBACK FAILED | a human must look at $HP"; exit 5
  fi
fi
echo "--- rules now in force, as the file holds them"; hba_rules | sed 's/^/  /'

# ---- proofs -----------------------------------------------------------------------------------
fail=0
# The roles of the NEW list must open the store (the ones whose password is known here), and must
# be refused the 'postgres' database. A role of the list whose password is not known here is
# named as NOT TAKEN: the list is a statement about access, not about the sessions of every role.
for r in $(printf '%s' "$NEW_LIST" | tr ',' ' '); do
  if ! password_known "$r"; then
    echo "PROOF | NOT TAKEN | $r is on the access list but no password is known here: its session is not proven (--probe-role, or create-seat-role.sh)"
    continue
  fi
  a="$(attempt "$r" unified_store)"
  if works "$a"; then echo "PROOF | $r opens the store over TCP (public port, its own password)"
  else echo "PROOF | FAIL | $r does not open the store over TCP: $(printf '%s\n' "$a" | head -n 1 | cut -c1-150)"; fail=1; fi
  p="$(attempt "$r" postgres)"
  if rejected "$p"; then echo "PROOF | $r is refused the 'postgres' database over TCP"
  else echo "PROOF | FAIL | $r reaches the 'postgres' database over TCP: $(printf '%s\n' "$p" | head -n 1 | cut -c1-150)"; fail=1; fi
done
# The roles that were on the list and are not on it any more must be REFUSED: that is the whole
# point of the change. (The shared role leaves the list in the last step of the plan: it must be
# refused then, not merely absent.)
for r in $(printf '%s' "$CUR_LIST" | tr ',' ' '); do
  in_list "$NEW_LIST" "$r" && continue
  d="$(tcp_pw "$r" unified_store host.docker.internal "$HOST_PORT" "definitely-not-the-password-000000000000")"
  if rejected "$d"; then echo "PROOF | $r is refused the store over TCP (removed from the access list)"
  else echo "PROOF | FAIL | $r is still reachable over TCP: $(printf '%s\n' "$d" | head -n 1 | cut -c1-150)"; fail=1; fi
done
adm_tcp="$(tcp_env store_admin unified_store host.docker.internal "$HOST_PORT")"
if rejected "$adm_tcp"; then echo "PROOF | the administration role is refused over TCP (its password no longer opens the public port)"
else echo "PROOF | FAIL | the administration role is still reachable over TCP: $(printf '%s\n' "$adm_tcp" | head -n 1 | cut -c1-150)"; fail=1; fi
adm_loop="$(admin_loopback)"
case "$adm_loop" in
  1) echo "PROOF | the administration role still proves its password over TCP (from inside the container)";;
  NO-VERDICT*) if [ "$CONTAINER" = "postgres_production" ]; then
                 echo "PROOF | FAIL | $adm_loop. On production the loopback administration rule must be proven: store the administration password first (rotate-store-admin-password.sh)"
                 fail=1
               else echo "PROOF | SKIPPED | no administration password available to prove the loopback rule: $adm_loop"; fi;;
  *) echo "PROOF | FAIL | the administration role can no longer prove its password over TCP: $(printf '%s' "$adm_loop" | cut -c1-150)"; fail=1;;
esac
sock_admin="$(sock_q "select 'socket-OK '||current_user" | head -n 1)"
case "$sock_admin" in
  socket-OK*) echo "PROOF | the local socket still works for the administration role ($sock_admin)";;
  *) echo "PROOF | FAIL | the local socket no longer works: $sock_admin"; fail=1;;
esac

if [ "$fail" -ne 0 ]; then
  if [ "$WRITE" = "0" ]; then
    echo "PROOF FAILED | nothing was written by this run: the access list asked for is in place and does NOT prove - a human must look at $HP"
    exit 4
  fi
  echo "STOP | a proof failed - restoring the previous file"
  restore_backup "$HP.bak-$stamp" || { echo "ROLLBACK FAILED | a human must look at $HP"; exit 5; }
  ok_after=0
  for r in $(printf '%s' "$KNOWN" | tr ',' ' '); do
    in_list "$CUR_LIST" "$r" || continue
    a="$(attempt "$r" unified_store)"; works "$a" && ok_after=1
  done
  # When the state before the change was "refused by the list" (see BEFORE), that is what
  # must be found again. The file itself is verified apart: byte-identical to the backup,
  # it parses, it is reloaded (restore_backup).
  if [ "$ok_after" != "1" ] && [ "$BEFORE_KIND" = "list" ]; then
    a="$(attempt "$CARRIER" unified_store)"; rejected "$a" && ok_after=1
  fi
  if [ "$ok_after" = "1" ]; then
    if [ "$BEFORE_KIND" = "list" ]; then echo "ROLLED BACK | the previous file is restored and in force again on $CONTAINER (byte-identical to the backup, it parses): $CARRIER is refused by the access list again, as before"
    else echo "ROLLED BACK | the previous rules are in force again on $CONTAINER: a role that worked before works again"; fi
    exit 4
  fi
  if [ "$BEFORE_KIND" = "list" ]; then echo "ROLLBACK FAILED | the previous file is back and parses, but $CARRIER is not refused by the access list again: look at $HP"
  else echo "ROLLBACK FAILED | the previous file is back and parses, but no role that worked before opens the store now: look at $HP"; fi
  exit 5
fi

# The way back, with the flags this run needed (third review, finding 11: the hint used to be
# printed without the ones that make it run).
rollback_hint="bash $0 --rollback --container $CONTAINER"
[ "$HOST_PORT" != "5433" ] && rollback_hint="$rollback_hint --host-port $HOST_PORT"
[ "$ALLOW_PROD" = "1" ] && rollback_hint="$rollback_hint --allow-production"
if [ "$WRITE" = "1" ]; then
  echo "APPLIED | access list on $CONTAINER: $NEW_LIST | at $(date -u +%Y-%m-%dT%H:%M:%SZ) | backup $HP.bak-$stamp"
  echo "ROLLBACK | $rollback_hint"
else
  echo "PROVEN | the access list in place on $CONTAINER ($CUR_LIST) proves as it stands: nothing was written by this run"
  echo "ROLLBACK | $rollback_hint"
fi
exit 0
