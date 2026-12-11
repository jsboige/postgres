#!/usr/bin/env bash
# #5072 option (b), phase 1 - cap the TCP surface of the store to the least-privilege fleet role.
#
#   bash myia_postgres/scripts/security/apply-5072-step2-hba.sh --check    --container NAME
#   bash myia_postgres/scripts/security/apply-5072-step2-hba.sh --apply    --container NAME [--allow-production]
#   bash myia_postgres/scripts/security/apply-5072-step2-hba.sh --rollback --container NAME
#
#   --check     (default) READ-ONLY: prints the rules in force, the rules that would apply
#               instead, and the measured consequences. It writes nothing and touches no secret.
#   --apply     writes the capped rule set, reloads the server (no restart), then PROVES the
#               result: the seats' path still works, the administration role and the other
#               databases are refused over TCP, the local socket still works. If any proof
#               fails, the previous file is restored, the server reloaded, and the exit code says so.
#   --rollback  restores the file taken by --apply (inside the container), reloads, and proves
#               that the fleet path works again.
#
# What it changes (pg_hba.conf), in the order the server reads them (first match wins):
#   +  host unified_store store_admin   127.0.0.1/32   scram-sha-256
#      (the administration role still proves its password, from inside the container only)
#   +  host unified_store <allowed roles>   all        scram-sha-256
#      (the seats' roles, comma-separated)
#   =  local all all trust                       (unchanged: the socket inside the container)
#   =  host  all all 127.0.0.1/32 trust          (unchanged)
#   =  host  all all ::1/128 trust               (unchanged)
#   +  host  all all all reject                  (everything else is refused)
#   -  host  all all all scram-sha-256           (removed: any role, any database, anywhere)
#
# Two measurements drive this shape (throwaway container, 2026-12-11):
#   1. pg_hba does NOT apply the group membership: a role that is a MEMBER of store_fleet is
#      refused by a rule naming store_fleet. The seat roles must therefore be named one by one
#      in the rule - pg_hba accepts a comma-separated list of role names.
#   2. The columns are TYPE DATABASE USER ADDRESS METHOD: a rule written with the role in the
#      database column matches nothing. The rule above names the DATABASE (unified_store) first,
#      then the roles.
# The group role store_fleet still carries the PRIVILEGES (that part works through membership,
# measured), so the privileges and the access list are two different things to maintain.
#
# Why this is not the whole of (b): the Docker publish rule masks the client address (every
# session arrives from the bridge gateway, measured 2026-12-11), so pg_hba cannot tell a seat
# on the local network from a client on the Internet. This phase removes from the public port
# everything that is not the store's own least-privilege role; closing the public path itself
# is a network-layer action (Freebox NAT -> myia-po-2023:IISManagement) and is NOT done here.
#
# No secret is printed, put on a command line, or written inside the container. The negative
# proofs need no password: pg_hba decides before the authentication, so a rejected connection
# is refused whatever the credentials are.
#
# exit 0 = check done, or apply verified, or rollback done
#      2 = usage
#      3 = refused (precondition or interlock): nothing was written
#      4 = apply failed and was ROLLED BACK
#      5 = apply failed and the rollback ALSO failed: a human is needed
set -uo pipefail
export MSYS_NO_PATHCONV=1      # Git Bash would rewrite container paths into Windows paths

HERE="$(dirname "$0")"
REPO_ROOT="$(dirname "$(dirname "$(dirname "$HERE")")")"   # no cd: the shell discipline forbids it in a compound command
MODE=check
CONTAINER=""
ALLOW_PROD=0
HOST_PORT=5433
ALLOWED_ROLES="unified_store"      # the roles allowed on the TCP surface
ENV_FILE="$REPO_ROOT/myia_postgres/.env"
while [ $# -gt 0 ]; do
  case "$1" in
    --check)            MODE=check;;
    --apply)            MODE=apply;;
    --rollback)         MODE=rollback;;
    --container)        CONTAINER="${2:-}"; shift;;
    --host-port)        HOST_PORT="${2:-}"; shift;;
    --allow-role)       ALLOWED_ROLES="$ALLOWED_ROLES,${2:-}"; shift;;
    --env-file)         ENV_FILE="${2:-}"; shift;;
    --allow-production) ALLOW_PROD=1;;
    *) echo "usage: $0 [--check|--apply|--rollback] --container NAME [--host-port N] [--allow-role NAME] [--env-file PATH] [--allow-production]"; exit 2;;
  esac
  shift
done
[ -n "$CONTAINER" ] || { echo "REFUSED | --container is mandatory: a rehearsal must name its container explicitly"; exit 2; }

# Interlock: applying to production needs an explicit second flag (the exercise of 2026-12-11:
# a rehearsal that forgot to name its container hit production four times).
if [ "$MODE" = "apply" ] && [ "$CONTAINER" = "postgres_production" ] && [ "$ALLOW_PROD" -ne 1 ]; then
  echo "REFUSED | applying to postgres_production needs --allow-production (it changes who can open the store from the network)"
  exit 3
fi

WORK="$REPO_ROOT/.tmp/hba.$$"
mkdir -p "$WORK" || { echo "REFUSED | cannot create the working directory $WORK"; exit 3; }
cleanup() { rm -f "$WORK/current" "$WORK/new" "$WORK/body" "$WORK/keep"; rmdir "$WORK" 2>/dev/null; }   # named files only
trap cleanup EXIT

# ---- helpers ----------------------------------------------------------------------------------
sock_q() {   # sock_q "SQL" -> one line, read over the LOCAL socket (the socket trusts: no password)
  docker exec "$CONTAINER" psql -X -q -At -v ON_ERROR_STOP=1 -h /var/run/postgresql -U store_admin -d postgres -c "$1" 2>&1
}
hba_path()  { docker exec "$CONTAINER" sh -c 'echo "$PGDATA/pg_hba.conf"' 2>/dev/null | tr -d '\r'; }
hba_rules() { sock_q "select count(*)||' rules | '||coalesce(string_agg(line_number||':'||type||'/'||coalesce(array_to_string(database,','),'-')||'/'||coalesce(array_to_string(user_name,','),'-')||'/'||coalesce(address,'-')||'/'||auth_method,' ; ' order by line_number),'') from pg_hba_file_rules;"; }
hba_errors(){ sock_q "select count(*) from pg_hba_file_rules where error is not null;"; }

# tcp_try ROLE DB HOST PORT -> prints the server's answer, without a secret.
# The password comes from the container's own environment (POSTGRES_PASSWORD = the fleet
# password): never echoed, never printed, never on a command line.
tcp_try() {
  local sh
  # The double quotes are the outer ones, so the single quotes of the SQL stay literal; the
  # \$POSTGRES_PASSWORD is escaped so that the CONTAINER expands its own variable.
  sh="export PGPASSWORD=\$POSTGRES_PASSWORD PGCONNECT_TIMEOUT=8; psql -h $3 -p $4 -U $1 -d $2 -tAc 'select 1' 2>&1"
  docker exec "$CONTAINER" sh -c "$sh" 2>&1 | tr -d '\r' | head -n 2
}
fleet_tcp() { tcp_try unified_store unified_store host.docker.internal "$HOST_PORT" | head -n 1; }

# The administration password lives in its own place (the env file, or PG_ADMIN_PASSWORD for a
# rehearsal). It is NEVER the fleet password, and it never reaches a command line: it travels
# on stdin, into the container, into the client environment.
ADMIN_LINE='^STORE_ADMIN_PASSWORD=[0-9a-f]{64}$'
admin_password() {
  if [ -n "${PG_ADMIN_PASSWORD:-}" ]; then printf '%s' "$PG_ADMIN_PASSWORD"; return 0; fi
  [ -f "$ENV_FILE" ] || return 1
  grep -E "$ADMIN_LINE" "$ENV_FILE" | head -n 1 | cut -d= -f2- | tr -d '\r'
}
# tcp_try_admin HOST PORT -> 0 = the session opened, 1 = refused, 2 = no password available.
tcp_try_admin() {
  local pw sh
  pw="$(admin_password)" || { echo "NO-VERDICT | no administration password available"; return 2; }
  [ -n "$pw" ] || { echo "NO-VERDICT | the administration password is empty"; return 2; }
  sh="IFS= read -r PGPASSWORD; export PGPASSWORD; PGCONNECT_TIMEOUT=8 psql -h $1 -p $2 -U store_admin -d unified_store -tAc 'select 1' 2>&1"
  printf '%s\n' "$pw" | docker exec -i "$CONTAINER" sh -c "$sh" 2>&1 | tr -d '\r' | head -n 2
}

# verify_written HOSTFILE : the file inside the container must be byte-identical to the one
# prepared on the host. Measured on 2026-12-11: a `docker exec` without -i can deliver no
# stdin at all, and the file was then EMPTY - the server kept the previous rules while the
# script believed it had written them.
verify_written() {
  local a b
  a="$(sha256sum "$1" | cut -d' ' -f1)"
  b="$(docker exec "$CONTAINER" sha256sum "$HP" 2>/dev/null | cut -d' ' -f1 | tr -d '\r')"
  if [ -n "$a" ] && [ "$a" = "$b" ]; then echo "PASS | the file in the container is byte-identical to the prepared one"; return 0; fi
  echo "FAIL | the file in the container differs from the prepared one (host=$a container=${b:-none})"
  return 1
}

# ---- preconditions (read-only) ----------------------------------------------------------------
[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" = "true" ] || { echo "REFUSED | container $CONTAINER is not running"; exit 3; }
HP="$(hba_path)"; [ -n "$HP" ] || { echo "REFUSED | pg_hba.conf not found in $CONTAINER"; exit 3; }

pre="$(sock_q "select 'fleet='||rolname||' super='||rolsuper||' login='||rolcanlogin from pg_roles where rolname='unified_store'")"
case "$pre" in
  *"fleet=unified_store super=false login=true"*) ;;
  *) echo "REFUSED | precondition: the fleet role must be a non-superuser login (got: $pre)"; exit 3;;
esac
[ "$(sock_q "select count(*) from pg_database where datname='unified_store'")" = "1" ] || { echo "REFUSED | the unified_store database is absent"; exit 3; }

# Every allowed role must exist and be a non-superuser login: a rule naming a role that does
# not exist parses, but it silently lets nothing through; a rule naming a superuser would
# hand the public port the administration rights this whole work removes.
for r in ${ALLOWED_ROLES//,/ }; do
  rp="$(sock_q "select coalesce('role='||rolname||' super='||rolsuper||' login='||rolcanlogin,'absent') from pg_roles where rolname='$r'")"
  case "$rp" in
    "role=$r super=false login=true"*) ;;
    *) echo "REFUSED | allowed role '$r' is not a non-superuser login (got: $rp)"; exit 3;;
  esac
done

# The administration role must be a login superuser (it owns the objects and runs the
# migrations) and must NOT be in the list of the roles allowed on the public surface.
case "$ALLOWED_ROLES" in
  *store_admin*) echo "REFUSED | the administration role must not be in the allowed list"; exit 3;;
esac
adm="$(sock_q "select coalesce('role='||rolname||' super='||rolsuper||' login='||rolcanlogin,'absent') from pg_roles where rolname='store_admin'")"
case "$adm" in
  "role=store_admin super=true login=true"*) ;;
  *) echo "REFUSED | the administration role must be a login superuser (got: $adm)"; exit 3;;
esac

if [ "$MODE" = "check" ]; then
  echo "=== CHECK | container $CONTAINER | $HP"
  echo "--- rules in force (pg_hba_file_rules, loaded state)"
  hba_rules | sed 's/^/  /'
  echo "  parse errors: $(hba_errors)"
  echo "--- rules that would apply with the cap"
  echo "  host unified_store store_admin 127.0.0.1/32 scram-sha-256"
  echo "  host unified_store $ALLOWED_ROLES all scram-sha-256"
  echo "  host all all all reject"
  echo "--- measured consequences"
  echo "  fleet over TCP (host.docker.internal:$HOST_PORT)  : $(fleet_tcp)"
  echo "  fleet over TCP to the 'postgres' database    : $(tcp_try unified_store postgres host.docker.internal "$HOST_PORT" | head -n 1)"
  echo "  admin over TCP (store_admin, unified_store)  : $(tcp_try store_admin unified_store host.docker.internal "$HOST_PORT" | head -n 1)"
  echo "  local socket (admin, no password)            : $(sock_q "select 'socket-OK '||current_user" | head -n 1)"
  echo "  client addresses seen by the server          : $(sock_q "select coalesce(string_agg(distinct client_addr::text,','),'none') from pg_stat_activity where backend_type='client backend'")"
  echo "NOTE | the addresses are all the Docker bridge gateway: the publish rule masks the origin,"
  echo "       so pg_hba cannot distinguish a local seat from an Internet client. (b) is not settled here."
  exit 0
fi

if [ "$MODE" = "rollback" ]; then
  # The backup is read INSIDE the container and written back inside it: a host->container copy
  # of a path under $PGDATA is rewritten by MSYS into a Windows path (measured 2026-12-11).
  # The backups are listed by NAME, not by date: they are created with cp -p (the mtime of the
  # source is kept), so every one of them carries the same date and `ls -t` restored the OLDEST
  # backup instead of the newest (measured 2026-12-11 on the throwaway container).
  bak="$(docker exec "$CONTAINER" sh -c 'ls -1 "$PGDATA"/pg_hba.conf.bak-* 2>/dev/null | sort | tail -n 1' | tr -d '\r')"
  [ -n "$bak" ] || { echo "REFUSED | no backup file found in the container"; exit 3; }
  docker exec -u postgres "$CONTAINER" cp -p "$bak" "$HP" 2>&1 | sed 's/^/  /'
  rc=$?
  if [ "$rc" -ne 0 ]; then echo "STOP | the backup could not be restored (rc=$rc)"; exit 3; fi
  docker exec -u postgres "$CONTAINER" chmod 600 "$HP" 2>&1 | sed 's/^/  /'
  sock_q "select pg_reload_conf();" >/dev/null
  sleep 1
  echo "restored $bak -> $HP ; parse errors: $(hba_errors)"
  echo "fleet over TCP after rollback: $(fleet_tcp)"
  echo "ROLLBACK | done on $CONTAINER at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  exit 0
fi

# ---- apply -----------------------------------------------------------------------------------
if docker exec "$CONTAINER" sh -c 'grep -q "#5072 (b) phase 1" "$PGDATA/pg_hba.conf"' 2>/dev/null; then
  echo "REFUSED | the cap is already in force in $CONTAINER (marker present) - nothing changed"
  exit 3
fi

before="$(fleet_tcp)"
case "$before" in
  1) : ;;
  *) echo "REFUSED | the fleet path does not work BEFORE the change (got: $before) - nothing changed"; exit 3;;
esac

stamp="$(date -u +%Y%m%dT%H%M%SZ)"
# 1. read the current file on the host, 2. drop the open TCP rule, 3. append the capped rules
# The new rules go FIRST (before the loopback trust rules): pg_hba applies the FIRST rule that
# matches, so the administration rule must come before "host all all 127.0.0.1/32 trust",
# otherwise the administration role would never be asked for its password.
docker exec "$CONTAINER" cat "$HP" > "$WORK/current" 2>/dev/null || { echo "STOP | the current file could not be read"; exit 3; }
grep -v -E '^host[[:space:]]+all[[:space:]]+all[[:space:]]+all[[:space:]]+' "$WORK/current" > "$WORK/body" || { echo "STOP | the new file could not be built"; exit 3; }
grep -E '^(host|local)[[:space:]]' "$WORK/body" > "$WORK/keep" || true
{
  echo ''
  echo '# #5072 (b) phase 1 - the public TCP surface serves the least-privilege fleet role only.'
  echo "# Added 2026-12-11 by myia-ai-01:postgres. Previous content: pg_hba.conf.bak-$stamp"
  echo "# Columns: TYPE DATABASE USER ADDRESS METHOD."
  echo "host    unified_store   store_admin    127.0.0.1/32    scram-sha-256"
  echo "host    unified_store   $ALLOWED_ROLES   all             scram-sha-256"
  cat "$WORK/keep"
  echo 'host    all             all             all             reject'
} > "$WORK/new"
grep -q "#5072 (b) phase 1" "$WORK/new" || { echo "STOP | the new file does not carry the marker"; exit 3; }
grep -q '^host    unified_store   store_admin' "$WORK/new" || { echo "STOP | the administration rule is missing"; exit 3; }

# 4. inside the container: keep a copy, then put the new file in place.
# The file goes through the container's OWN stdin (no docker cp): MSYS rewrites a container
# path into a Windows path (measured 2026-12-11).
docker exec -u postgres "$CONTAINER" cp -p "$HP" "$HP.bak-$stamp" 2>&1 | sed 's/^/  /'
rc=${PIPESTATUS[0]:-0}
[ "$rc" -eq 0 ] || { echo "STOP | the backup copy failed (rc=$rc) - the server still runs the old rules"; exit 3; }
docker exec -i -u postgres "$CONTAINER" sh -c 'cat > "$1"' sh "$HP" < "$WORK/new" 2>&1 | sed 's/^/  /'
rc=${PIPESTATUS[0]:-0}
[ "$rc" -eq 0 ] || { echo "STOP | the new file could not be written (rc=$rc) - the server still runs the old rules"; exit 3; }
docker exec -u postgres "$CONTAINER" chmod 600 "$HP" 2>&1 | sed 's/^/  /'
if ! verify_written "$WORK/new"; then
  echo "STOP | the file was not written as prepared - restoring the previous one"
  docker exec -u postgres "$CONTAINER" cp -p "$HP.bak-$stamp" "$HP" 2>&1 | sed 's/^/  /'
  sock_q "select pg_reload_conf();" >/dev/null
  sleep 1
  echo "ROLLED BACK | previous rules restored on $CONTAINER"
  exit 4
fi

sock_q "select pg_reload_conf();" >/dev/null
sleep 1
errs="$(hba_errors)"
if [ "$errs" != "0" ]; then
  echo "STOP | the new file does not parse ($errs errors): $(sock_q "select string_agg(line_number||': '||error,' | ') from pg_hba_file_rules where error is not null")"
  echo "STOP | restoring the previous file"
  docker exec -u postgres "$CONTAINER" cp -p "$HP.bak-$stamp" "$HP" 2>&1 | sed 's/^/  /'
  sock_q "select pg_reload_conf();" >/dev/null
  echo "ROLLED BACK | previous rules restored on $CONTAINER"
  exit 4
fi

echo "--- rules now in force"; hba_rules | sed 's/^/  /'

fail=0
fleet_after="$(fleet_tcp)"
case "$fleet_after" in
  1) echo "PROOF | the seats' path still works over TCP (fleet role, unified_store)";;
  *) echo "PROOF | FAIL | the fleet path broke: $fleet_after"; fail=1;;
esac

db_postgres="$(tcp_try unified_store postgres host.docker.internal "$HOST_PORT" | head -n 1)"
case "$db_postgres" in
  *"rejects"*|*"no pg_hba.conf entry"*) echo "PROOF | the 'postgres' database is refused over TCP";;
  *) echo "PROOF | FAIL | the 'postgres' database is still reachable over TCP: $db_postgres"; fail=1;;
esac

admin_tcp="$(tcp_try store_admin unified_store host.docker.internal "$HOST_PORT" | head -n 1)"
case "$admin_tcp" in
  *"rejects"*|*"no pg_hba.conf entry"*) echo "PROOF | the administration role is refused over TCP (its password no longer opens the public port)";;
  *) echo "PROOF | FAIL | the administration role is still reachable over TCP: $admin_tcp"; fail=1;;
esac

# The administration role must still be able to PROVE its password over TCP, from inside the
# container only (the loopback rule). Without this, the password rotation would have no
# proof left once the cap is in force.
admin_loop="$(tcp_try_admin 127.0.0.1 5432 | head -n 1)"
case "$admin_loop" in
  1) echo "PROOF | the administration role still proves its password over TCP (from inside the container)";;
  NO-VERDICT*) echo "PROOF | SKIPPED | no administration password available to prove it: $admin_loop";;
  *) echo "PROOF | FAIL | the administration role can no longer prove its password over TCP: $admin_loop"; fail=1;;
esac

sock_admin="$(sock_q "select 'socket-OK '||current_user" | head -n 1)"
case "$sock_admin" in
  socket-OK*) echo "PROOF | the local socket still works for the administration role ($sock_admin)";;
  *) echo "PROOF | FAIL | the local socket no longer works: $sock_admin"; fail=1;;
esac

if [ "$fail" -ne 0 ]; then
  echo "STOP | a proof failed - restoring the previous file"
  docker exec -u postgres "$CONTAINER" cp -p "$HP.bak-$stamp" "$HP" 2>&1 | sed 's/^/  /'
  sock_q "select pg_reload_conf();" >/dev/null
  sleep 1
  if [ "$(hba_errors)" = "0" ]; then
    echo "ROLLED BACK | the previous rules are in force again on $CONTAINER; fleet path: $(fleet_tcp)"
    exit 4
  fi
  echo "ROLLBACK FAILED | the previous file is back but does not parse - a human must look at $HP"
  exit 5
fi

echo "APPLIED | the cap is in force on $CONTAINER at $(date -u +%Y-%m-%dT%H:%M:%SZ) | backup $HP.bak-$stamp"
echo "ROLLBACK | bash $0 --rollback --container $CONTAINER"
exit 0
