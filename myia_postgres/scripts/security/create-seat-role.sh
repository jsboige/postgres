#!/usr/bin/env bash
# #5072 option (c), step 2 - creates (or removes) the nominative role of ONE seat, and proves it.
#
#   bash myia_postgres/scripts/security/create-seat-role.sh (--seat <machine>.<workspace> | --seat-path <machine>:<workspace path>)
#        [--remove] [--check] [--list-in-hba] [--store-in PATH] [--container NAME] [--db NAME]
#        [--host-port N] [--admin-env-file PATH] [--allow-production]
#
# --seat-path takes the workspace the way the seats know it ("d:/Dev/CoursIA-2") and derives the
# role name from it ("seat.myia-po-2023.d-dev-coursia-2"): lowercased, every character that is
# not a letter, a digit, the dot, the dash or the underscore becomes a dash, runs of dashes
# collapse, the ends are trimmed. The result is printed, so the seat reads back its own name.
#
# CREATION (the default), in order:
#   1. creates the group role store_fleet (NOLOGIN) if it is absent, and re-asserts the DML
#      rights of the store on it (tables, sequences, and the tables created later); the shared
#      role unified_store becomes a member, so nothing changes for it;
#   2. creates the seat role: LOGIN, NOSUPERUSER, NOCREATEDB, NOCREATEROLE, NOREPLICATION,
#      NOBYPASSRLS, member of store_fleet, with a password taken from the operating system's
#      generator (32 bytes of /dev/urandom);
#   3. with --list-in-hba, adds the role to the access list of the #5072 (b) cap
#      (apply-5072-step2-hba.sh, which proves the session over the public port itself);
#   4. PROVES the role: its attributes, its membership, a session over TCP with its password,
#      a read on a real table, and the refusal of an administration statement;
#   5. hands the password over ONCE: written to the NEW file given by --store-in.
# If a proof fails, this run is UNDONE: the role is removed from the access list and dropped.
# No role is ever left with a password nobody holds.
#
# --remove: the seat role leaves - a machine is retired, or its password is lost (the role is
#   removed and created again: no object belongs to a seat role, its rights travel with the
#   group). Under the cap it is removed from the access list FIRST (the cap script proves it is
#   refused), then its open sessions are asked to end, then it is dropped, then the absence is
#   proven. A role that could not be taken off the access list is NOT dropped.
#
# --remove-group: the group role store_fleet leaves - the last gesture of the way back from
#   step 2. Its rights on the store are revoked (tables, sequences, the default privileges, the
#   schema), the shared role is detached, the role is dropped: in ONE transaction. REFUSED while
#   a seat role exists (it holds its rights through the group). The shared role keeps its own
#   rights, and that is proven before and after. The cap and the seats are removed first:
#   apply-5072-step2-hba.sh --rollback-all, then --remove for each seat.
#
# THIS SCRIPT WRITES. Two interlocks follow from an incident of 2026-12-11, where it was run on
# production as if it were a probe and created two roles there:
#   --check              read-only: says what WOULD happen. Creates nothing, changes nothing.
#   --allow-production   REQUIRED to create or remove on postgres_production. Without it the run
#                        is REFUSED before the first statement.
#
# Where the password goes - never to a dashboard, an issue, a message, a log, nor to the
# standard output:
#   --store-in PATH      written to a NEW file (mode 600): PGUSER and PGPASSWORD. PATH must not
#                        exist, must be ignored by git when it is inside a repository, and must
#                        NOT be the file docker compose reads (myia_postgres/.env): every key of
#                        that file is injected into the database container's environment.
#   There is no "print it" mode, on purpose. Measured on 2026-12-11: the commands of an agent
#   session on this host were rows of the conversation store within 13 minutes of being typed,
#   readable by the shared account of every seat. A password printed here would be fleet-wide.
#   A human who needs to see a value reads the file.
#
# Why --list-in-hba exists: measured on 2026-12-11, once the #5072 (b) cap is in force a role
# that is not on its access list is REFUSED before authentication, so a new seat role cannot be
# proven - and cannot work - until it is on the list. The cap is updated and the role proven in
# the same run, and undone in the same run.
#
# exit 0 = the role exists, is proven, and its password was handed over (or: it is removed and
#          proven absent; or --check: possible)
#      2 = usage
#      3 = refused (precondition or interlock): nothing was created
#      4 = stopped after a creation: this run was undone as far as possible (the lines say what)
#      5 = stopped, and the undo or the removal itself failed: a human is needed (the lines say
#          what remains)
set -uo pipefail
export MSYS_NO_PATHCONV=1      # Git Bash would rewrite container paths into Windows paths

# The script's own directory, absolute, whatever the launch directory is ("cygpath -m ." returns
# "." on this host, measured 2026-12-11; "cygpath -am ." is absolute).
abs_dir() { if command -v cygpath >/dev/null 2>&1; then cygpath -am "$1"; else (cd "$1" && pwd); fi; }
HERE="$(abs_dir "$(dirname "$0")")"
APP_ROOT="$(dirname "$(dirname "$HERE")")"
REPO_ROOT="$(dirname "$APP_ROOT")"
[ -f "$REPO_ROOT/myia_postgres/scripts/security/create-seat-role.sh" ] || { echo "REFUSED | the repository root was not resolved from this script's location (got '$REPO_ROOT')"; exit 3; }
case "$REPO_ROOT" in [A-Za-z]:/*|/*) ;; *) echo "REFUSED | the repository root is not an absolute path (got '$REPO_ROOT')"; exit 3;; esac
HBA_SCRIPT="$HERE/apply-5072-step2-hba.sh"
SEAT=""
SEAT_PATH=""
CONTAINER="postgres_production"
DB="unified_store"
HOST_PORT=5433
STORE_IN=""
ADMIN_ENV_FILE=""
ACTION=create
CHECK=0
LIST_IN_HBA=0
ALLOW_PROD=0
usage() { echo "usage: $0 (--seat <machine>.<workspace> | --seat-path <machine>:<workspace path>) [--remove] [--check] [--list-in-hba] [--store-in PATH] [--container NAME] [--db NAME] [--host-port N] [--admin-env-file PATH] [--allow-production]"; echo "       $0 --remove-group [--check] [--container NAME] [--db NAME] [--allow-production]"; }
while [ $# -gt 0 ]; do
  case "$1" in
    --seat)             SEAT="${2:-}"; shift;;
    --seat-path)        SEAT_PATH="${2:-}"; shift;;
    --remove)           ACTION=remove; SAW_REMOVE=1;;
    --remove-group)     ACTION=remove-group; SAW_GROUP=1;;
    --check)            CHECK=1;;
    --list-in-hba)      LIST_IN_HBA=1;;
    --store-in)         STORE_IN="${2:-}"; shift;;
    --container)        CONTAINER="${2:-}"; shift;;
    --db)               DB="${2:-}"; shift;;
    --host-port)        HOST_PORT="${2:-}"; shift;;
    --admin-env-file)   ADMIN_ENV_FILE="${2:-}"; shift;;
    --allow-production) ALLOW_PROD=1;;
    --print-password)   echo "REFUSED | there is no --print-password: the output of a session is stored and read far beyond it (see the header). Say --store-in PATH (nothing was created)"; exit 3;;
    *) usage; exit 2;;
  esac
  shift
done
if [ "${SAW_GROUP:-0}" = "1" ]; then
  # The group is named in the script: no seat name, no list, no password destination.
  if [ "${SAW_REMOVE:-0}" = "1" ] || [ -n "$SEAT$SEAT_PATH$STORE_IN" ] || [ "$LIST_IN_HBA" = "1" ]; then
    echo "REFUSED | --remove-group takes no --seat, no --seat-path, no --remove, no --list-in-hba and no --store-in"; exit 2
  fi
elif [ -n "$SEAT_PATH" ]; then
  [ -z "$SEAT" ] || { echo "REFUSED | --seat and --seat-path are exclusive"; exit 2; }
  machine="${SEAT_PATH%%:*}"
  path="${SEAT_PATH#*:}"
  [ -n "$machine" ] && [ -n "$path" ] && [ "$machine" != "$SEAT_PATH" ] \
    || { echo "REFUSED | --seat-path wants <machine>:<workspace path> (the colon is the separator)"; exit 2; }
  slug="$(printf '%s' "$path" | tr 'A-Z' 'a-z' | sed -e 's/[^a-z0-9._-]/-/g' -e 's/--*/-/g' -e 's/^-//' -e 's/-$//')"
  [ -n "$slug" ] || { echo "REFUSED | --seat-path gives an empty name for '$SEAT_PATH'"; exit 2; }
  SEAT="$machine.$slug"
  echo "NAME | the seat path $SEAT_PATH gives the role name seat.$SEAT"
fi
if [ "$ACTION" != "remove-group" ]; then
  [ -n "$SEAT" ] || { echo "REFUSED | --seat (or --seat-path) is mandatory"; exit 2; }
  case "$SEAT" in
    *[!a-zA-Z0-9._-]*) echo "REFUSED | the seat name may only hold letters, digits, dot, dash and underscore"; exit 2;;
    pg_*) echo "REFUSED | the prefix pg_ is reserved by PostgreSQL"; exit 2;;
  esac
fi
ROLE="seat.$SEAT"
# The role name holds dots and dashes: in SQL it must be a quoted identifier. The charset checked
# above forbids the double quote, so the quoting is safe.
ROLE_SQL="\"$ROLE\""

sock_q() { docker exec "$CONTAINER" psql -X -q -At -v ON_ERROR_STOP=1 -h /var/run/postgresql -U store_admin -d postgres -c "$1" 2>&1; }
db_q()   { docker exec "$CONTAINER" psql -X -q -At -v ON_ERROR_STOP=1 -h /var/run/postgresql -U store_admin -d "$DB" -c "$1" 2>&1; }
role_shape() { sock_q "select coalesce((select 'role='||rolname||' super='||rolsuper||' login='||rolcanlogin from pg_roles where rolname='$1'),'absent')"; }
cap_installed() { docker exec "$CONTAINER" sh -c 'grep -q "#5072 (b) phase 1" "$PGDATA/pg_hba.conf"' 2>/dev/null; }
# The access list of the cap rule (empty when the cap is not installed), and the membership test.
access_list() { docker exec "$CONTAINER" sh -c 'grep -E "^host[[:space:]]+unified_store[[:space:]]+[^[:space:]]+[[:space:]]+all[[:space:]]+scram-sha-256" "$PGDATA/pg_hba.conf" | head -n 1' 2>/dev/null | tr -d '\r' | awk '{print $3}'; }
in_list()     { case ",$1," in *",$2,"*) return 0;; esac; return 1; }

# ---- interlocks: decided BEFORE the first statement --------------------------------------------
# Interlock 1. Production is the DEFAULT container. A run that changes roles there must say so.
if [ "$CHECK" != "1" ] && [ "$CONTAINER" = "postgres_production" ] && [ "$ALLOW_PROD" != "1" ]; then
  case "$ACTION" in remove) w="REMOVE a seat role";; remove-group) w="REMOVE the group role store_fleet";; *) w="CREATE roles";; esac
  echo "REFUSED | this run would $w on $CONTAINER. Add --allow-production to confirm, or --check to look without changing anything."
  echo "REFUSED | nothing was created, nothing was changed."
  exit 3
fi
# Interlock 2. For a creation, the password must have somewhere to go, decided BEFORE the role
# exists. A removal hands nothing over and handles the access list by itself.
if [ "$ACTION" = "remove" ] && { [ "$LIST_IN_HBA" = "1" ] || [ -n "$STORE_IN" ]; }; then
  echo "REFUSED | --remove takes neither --list-in-hba (the access list is handled) nor --store-in (there is no password to hand over)"; exit 2
fi
if [ "$ACTION" = "create" ] && [ "$CHECK" != "1" ] && [ -z "$STORE_IN" ]; then
  echo "REFUSED | say where the password goes: --store-in PATH, a new file (nothing was created)"
  exit 3
fi
# Interlock 3. --store-in: a NEW file, never the file docker compose reads, never committable.
if [ "$ACTION" = "create" ] && [ "$CHECK" != "1" ] && [ -n "$STORE_IN" ]; then
  sdir="$(abs_dir "$(dirname "$STORE_IN")")"; sfile="$(basename "$STORE_IN")"
  [ "$sdir/$sfile" = "$APP_ROOT/.env" ] && { echo "REFUSED | $APP_ROOT/.env is read by docker compose: every key of it enters the database container's environment (nothing was created)"; exit 3; }
  [ -e "$STORE_IN" ] && { echo "REFUSED | $STORE_IN exists: this script never overwrites a file (nothing was created)"; exit 3; }
  [ -d "$sdir" ] || { echo "REFUSED | the directory $sdir does not exist (nothing was created)"; exit 3; }
  if git -C "$sdir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git -C "$sdir" check-ignore -q -- "$sdir/$sfile" 2>/dev/null || { echo "REFUSED | $sdir/$sfile would be inside a git repository without being ignored (nothing was created)"; exit 3; }
    IGNORED="ignored by git"
  else
    IGNORED="outside any git repository"
  fi
fi
[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" = "true" ] || { echo "REFUSED | container $CONTAINER is not running"; exit 3; }
CAPPED=0; cap_installed && CAPPED=1
CUR_LIST=""; [ "$CAPPED" = "1" ] && CUR_LIST="$(access_list)"
# Interlock 4. Under the #5072 (b) cap a role that is not on the access list is refused before
# authentication: a new seat role is created WITH its place on the list, or not at all.
if [ "$ACTION" = "create" ] && [ "$CHECK" != "1" ] && [ "$CAPPED" = "1" ] && [ "$LIST_IN_HBA" != "1" ]; then
  echo "REFUSED | the #5072 (b) cap is in force on $CONTAINER: a new role is refused until it is on the access list. Add --list-in-hba. (nothing was created)"
  exit 3
fi
if [ "$ACTION" = "create" ] && [ "$LIST_IN_HBA" = "1" ] && [ "$CAPPED" != "1" ]; then
  echo "REFUSED | --list-in-hba asks for the #5072 (b) cap, which is NOT installed on $CONTAINER (nothing was created)"
  exit 3
fi
if [ "$LIST_IN_HBA" = "1" ] || { [ "$ACTION" = "remove" ] && [ "$CHECK" != "1" ] && [ -n "$CUR_LIST" ]; }; then
  [ -f "$HBA_SCRIPT" ] || { echo "REFUSED | $HBA_SCRIPT is absent"; exit 3; }
fi

# ---- preconditions (read-only) ----------------------------------------------------------------
adm="$(role_shape store_admin)"
case "$adm" in
  "role=store_admin super=true login=true"*) ;;
  *) echo "REFUSED | the administration role must be a login superuser (got: $adm)"; exit 3;;
esac
[ "$(sock_q "select count(*) from pg_database where datname='$DB'")" = "1" ] || { echo "REFUSED | the database $DB is absent"; exit 3; }

# ---- remove the group role: the last gesture of the way back from step 2 -----------------------
if [ "$ACTION" = "remove-group" ]; then
  LACK="select count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='public' and c.relkind='r' and not has_table_privilege('unified_store', c.oid, 'SELECT,INSERT,UPDATE,DELETE')"
  n_seats="$(sock_q "select count(*) from pg_roles where rolname like 'seat.%'")"
  case "$n_seats" in [0-9]*) ;; *) echo "REFUSED | the seat roles could not be counted: $(printf '%s' "$n_seats" | head -n 1 | cut -c1-140)"; exit 3;; esac
  grp="$(role_shape store_fleet)"
  shared="$(sock_q "select count(*) from pg_roles where rolname='unified_store'")"
  if [ "$CHECK" = "1" ]; then
    echo "=== CHECK | container $CONTAINER | database $DB | action: remove-group"
    echo "  group store_fleet : $grp"
    echo "  seat roles left   : $n_seats"
    echo "  shared role       : $([ "$shared" = "1" ] && echo "unified_store present" || echo "unified_store ABSENT")"
    if [ "$grp" = "absent" ]; then echo "  what WOULD happen : nothing - the group is absent (a removal would be refused)"
    elif [ "$n_seats" != "0" ]; then echo "  what WOULD happen : refused - $n_seats seat role(s) hold their rights through the group (remove them first: --remove)"
    else echo "  what WOULD happen : the rights of store_fleet on the store revoked (tables, sequences, default privileges, schema), the shared role detached, DROP ROLE store_fleet - in ONE transaction - then proven"; fi
    if [ "$CONTAINER" = "postgres_production" ]; then echo "  NOTE              : remove-group on $CONTAINER needs --allow-production; without it the run is refused."; fi
    echo "NOTE | this is a read-only check: no role was removed, no right was revoked, no file was written."
    exit 0
  fi
  case "$grp" in
    absent) echo "REFUSED | the group role store_fleet does not exist: nothing to remove (nothing changed)"; exit 3;;
    "role=store_fleet super=false login=false") ;;
    *) echo "REFUSED | store_fleet exists with an unexpected shape, a human must look: $grp"; exit 3;;
  esac
  [ "$n_seats" = "0" ] || { echo "REFUSED | $n_seats seat role(s) still exist: they hold their rights through the group. Remove them first (--remove) (nothing changed)"; exit 3; }
  lack_before="$(db_q "$LACK")"
  # ONE transaction over the socket: either the group is gone with its rights, or nothing changed.
  out="$({ echo "BEGIN;"
           echo "REVOKE ALL ON ALL TABLES IN SCHEMA public FROM store_fleet;"
           echo "REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM store_fleet;"
           echo "ALTER DEFAULT PRIVILEGES FOR ROLE store_admin IN SCHEMA public REVOKE ALL ON TABLES FROM store_fleet;"
           echo "ALTER DEFAULT PRIVILEGES FOR ROLE store_admin IN SCHEMA public REVOKE ALL ON SEQUENCES FROM store_fleet;"
           echo "REVOKE USAGE ON SCHEMA public FROM store_fleet;"
           [ "$shared" = "1" ] && echo "REVOKE store_fleet FROM unified_store;"
           echo "DROP ROLE store_fleet;"
           echo "COMMIT;"; } \
         | docker exec -i "$CONTAINER" psql -X -q -At -v ON_ERROR_STOP=1 -h /var/run/postgresql -U store_admin -d "$DB" 2>&1)"; rc=$?
  if [ "$rc" -ne 0 ] || [ "$(role_shape store_fleet)" != "absent" ]; then
    echo "STOP | the removal of the group FAILED (rc=$rc): the transaction was rolled back, the group and its rights are unchanged: $(printf '%s' "$out" | head -n 1 | cut -c1-200)"
    [ "$(role_shape store_fleet)" = "absent" ] && { echo "STOP | FAIL | the group is absent although the transaction reported a failure: a human must look"; exit 5; }
    exit 3
  fi
  echo "PROOF | the group role store_fleet is gone (absent from pg_roles)"
  if [ "$shared" = "1" ]; then
    m="$(sock_q "select count(*) from pg_auth_members am join pg_roles r on r.oid=am.member where r.rolname='unified_store'")"
    if [ "$m" = "0" ]; then echo "PROOF | the shared role unified_store is a member of no role"
    else echo "PROOF | FAIL | unified_store is still a member of $m role(s): a human must look"; exit 5; fi
    lack_after="$(db_q "$LACK")"
    case "$lack_after" in
      "$lack_before") echo "PROOF | the shared role keeps its own rights: tables of schema public where it lacks one of SELECT, INSERT, UPDATE, DELETE: $lack_after (before: $lack_before)";;
      *) echo "PROOF | FAIL | the shared role lost rights: tables where it lacks a DML right: $lack_after (before: $lack_before) - a human must look"; exit 5;;
    esac
  fi
  echo "REMOVED | store_fleet on $CONTAINER at $(date -u +%Y-%m-%dT%H:%M:%SZ) | seat roles left: $(sock_q "select count(*) from pg_roles where rolname like 'seat.%'")"
  exit 0
fi
existing="$(role_shape "$ROLE")"
case "$existing" in
  absent) ;;
  "role=$ROLE super=false"*) [ "$ACTION" = "create" ] && { echo "REFUSED | the role $ROLE already exists (nothing changed)"; exit 3; };;
  *) echo "REFUSED | $ROLE exists with an unexpected shape, a human must look: $existing"; exit 3;;
esac
fleet="$(role_shape store_fleet)"
case "$fleet" in
  absent|"role=store_fleet super=false login=false") ;;
  *) [ "$ACTION" = "create" ] && { echo "REFUSED | store_fleet exists with an unexpected shape, a human must look: $fleet (nothing changed)"; exit 3; };;
esac
ON_LIST=0; [ "$CAPPED" = "1" ] && in_list "$CUR_LIST" "$ROLE" && ON_LIST=1
NOT_A_SEAT=""; case "$SEAT" in unified_store|store_admin|store_fleet) [ "$ACTION" = "remove" ] && NOT_A_SEAT=1;; esac   # a name that is not a seat role

# ---- --check: read-only, nothing is changed below ----------------------------------------------
if [ "$CHECK" = "1" ]; then
  echo "=== CHECK | container $CONTAINER | database $DB | action: $ACTION"
  echo "  role              : $ROLE"
  if [ "$NOT_A_SEAT" = "1" ]; then echo "  NOTE              : $SEAT is not a seat role: this script never removes the shared role, the administration role or the group"; fi
  if [ "$ACTION" = "remove" ]; then
    echo "  state             : $existing"
    echo "  #5072 (b) cap     : $([ "$CAPPED" = "1" ] && echo "installed - access list: $CUR_LIST" || echo "not installed")"
    echo "  on the access list: $([ "$ON_LIST" = "1" ] && echo "yes - a removal takes it off FIRST, and proves it is refused" || echo "no")"
    if [ "$existing" = "absent" ] && [ "$ON_LIST" != "1" ]; then echo "  what WOULD happen : nothing - the role is absent and not on the access list (a removal would be refused)"
    else echo "  what WOULD happen : $( [ "$ON_LIST" = "1" ] && echo 'removed from the access list, then ' )its open sessions asked to end, REVOKE store_fleet, DROP ROLE, the absence proven"; fi
  else
    echo "  state             : $([ "$existing" = "absent" ] && echo "absent - the creation WOULD create it" || echo "$existing - the creation would be refused")"
    echo "  group store_fleet : $( [ "$fleet" = "absent" ] && echo "absent - it WOULD be created (NOLOGIN)" || echo "present - its rights would be re-asserted")"
    echo "  ordinary tables   : $(db_q "select count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='public' and c.relkind='r'") in schema public"
    echo "  shared role       : $(sock_q "select case when exists(select 1 from pg_roles where rolname='unified_store') then 'unified_store present' else 'unified_store ABSENT' end")"
    echo "  #5072 (b) cap     : $([ "$CAPPED" = "1" ] && echo "installed - a creation needs --list-in-hba" || echo "not installed - a creation must NOT use --list-in-hba")"
    echo "  password would go : ${STORE_IN:-NOWHERE: --store-in is mandatory for a creation}"
  fi
  if [ "$CONTAINER" = "postgres_production" ]; then echo "  NOTE              : $ACTION on $CONTAINER needs --allow-production; without it the run is refused."; fi
  echo "NOTE | this is a read-only check: no role was created or removed, no right was granted, no file was written."
  exit 0
fi

# ---- statements that must not fail silently ----------------------------------------------------
# Decided on the EXIT CODE alone: the previous calls discarded the status, and a server NOTICE
# must not be mistaken for a failure either (second independent review, finding 9).
must_sock() { local out rc; out="$(sock_q "$2")"; rc=$?
  [ "$rc" -eq 0 ] || { echo "STOP | $1 failed (rc=$rc): $(printf '%s' "$out" | head -n 1 | cut -c1-160)"; return 1; }
  [ -z "$out" ] || echo "INFO | $1: the server said: $(printf '%s' "$out" | head -n 1 | cut -c1-160)"; }
must_db()   { local out rc; out="$(db_q "$2")"; rc=$?
  [ "$rc" -eq 0 ] || { echo "STOP | $1 failed (rc=$rc): $(printf '%s' "$out" | head -n 1 | cut -c1-160)"; return 1; }
  [ -z "$out" ] || echo "INFO | $1: the server said: $(printf '%s' "$out" | head -n 1 | cut -c1-160)"; }

undo_seat() {   # removes the seat role THIS run created: detached from the group, then dropped
  sock_q "REVOKE store_fleet FROM $ROLE_SQL;" >/dev/null 2>&1
  if sock_q "DROP ROLE $ROLE_SQL;" >/dev/null 2>&1 && [ "$(role_shape "$ROLE")" = "absent" ]; then
    echo "UNDO | the role $ROLE was removed: it was created by this run"
  else
    echo "UNDO | FAIL | $ROLE could NOT be removed: drop it by hand, DROP ROLE \"$ROLE\""
    return 1
  fi
}
hba_args() { printf '%s' "--container $CONTAINER --host-port $HOST_PORT $([ "$ALLOW_PROD" = "1" ] && echo --allow-production)"; }
# Where the cap script reads the administration password (its loopback proof): only what this
# run names. Otherwise the cap script applies its own rule, and the production administration
# password never reaches another container. It goes through the environment, not a command line.
if [ -n "$ADMIN_ENV_FILE" ]; then export PG_ENV_FILE="$ADMIN_ENV_FILE"; fi

# A session over TCP with the seat's own password. ANTI-VACUOUS GUARD: a path that answers
# "authenticated" to ANY password proves nothing. The hba file of a fresh image carries "host all
# all 127.0.0.1/32 trust", and a trust rule wins over the scram rule that follows it (first match
# wins). So the path is CHOSEN BY MEASUREMENT: a deliberately wrong password must come back
# refused with "password authentication failed". Candidates: the container's own address (the way
# a client reaches the server) and 127.0.0.1 inside the container.
# Runs inside the container: $1 = role, $2 = database, $3 = path, $4 = the statement. The
# password is read on the first line of stdin. It holds no single quote.
SESS='IFS= read -r PGPASSWORD; export PGPASSWORD; case "$3" in loopback) IP=127.0.0.1;; *) IP=$(hostname -i 2>/dev/null | tr " " "\n" | grep -v "^127\." | head -n 1); [ -n "$IP" ] || IP=127.0.0.1;; esac; PGCONNECT_TIMEOUT=8 psql -X -h "$IP" -p 5432 -U "$1" -d "$2" -tAc "$4" 2>&1'
session() { printf '%s\n' "$1" | docker exec -i "$CONTAINER" sh -c "$SESS" sh "$ROLE" "$2" "$3" "$4" | tr -d '\r' | head -n 2; }

# ---- remove an existing seat role ---------------------------------------------------------------
# A removal that finds nothing says so and is REFUSED: an "already absent, exit 0" would turn a
# wrong name into a success (measured on the rehearsal container, 2026-12-11).
if [ "$NOT_A_SEAT" = "1" ]; then
  echo "REFUSED | $SEAT is not a seat role: the shared role, the administration role and the group are never removed by this script (nothing changed)"
  exit 3
fi
if [ "$ACTION" = "remove" ] && [ "$existing" = "absent" ] && [ "$ON_LIST" != "1" ]; then
  echo "REFUSED | the role $ROLE does not exist and is not on the access list: nothing to remove (nothing changed)"
  exit 3
fi
if [ "$ACTION" = "remove" ]; then
  if [ "$ON_LIST" = "1" ]; then
    echo "--- access list of the #5072 (b) cap: removing $ROLE"
    # shellcheck disable=SC2086
    bash "$HBA_SCRIPT" --apply --drop-role "$ROLE" $(hba_args); rc=$?
    [ "$rc" -eq 0 ] || { echo "STOP | $ROLE could not be removed from the access list (exit $rc): the role is NOT dropped - a human must look at the access list"; exit 5; }
  fi
  if [ "$existing" = "absent" ]; then
    echo "REMOVED | the list entry of $ROLE: the role was already absent and is now off the access list of the cap | container $CONTAINER at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    exit 0
  fi
  # The sessions of that one role, targeted by name. They are not needed to drop it; they are
  # ended because a role that leaves must not keep working until it times out.
  left="$(sock_q "select count(pg_terminate_backend(pid)) from pg_stat_activity where usename='$ROLE' and backend_type='client backend' and pid<>pg_backend_pid()")"
  case "$left" in ''|*[!0-9]*) echo "WARN | the sessions of $ROLE were not counted: $(printf '%s' "$left" | head -n 1 | cut -c1-140)";; *) echo "INFO | sessions of $ROLE asked to end: $left";; esac
  out="$(sock_q "REVOKE store_fleet FROM $ROLE_SQL; DROP ROLE $ROLE_SQL;")"; rc=$?
  if [ "$rc" -ne 0 ] || [ "$(role_shape "$ROLE")" != "absent" ]; then
    echo "STOP | $ROLE could NOT be dropped: $(printf '%s' "$out" | head -n 1 | cut -c1-200)"
    [ "$ON_LIST" != "1" ] || echo "INFO | it is off the access list of the cap: it is refused over TCP"
    echo "STOP | a human must look at $ROLE"
    exit 5
  fi
  gone="$(session "definitely-not-the-password-000000000000" "$DB" own-ip "select 1")"
  g1="$(printf '%s\n' "$gone" | head -n 1)"
  case "$g1" in
    1) echo "PROOF | FAIL | $ROLE still opens a session over TCP: $g1"; exit 5;;
  esac
  case "$gone" in
    *"does not exist"*|*"password authentication failed"*|*"no pg_hba.conf entry"*|*"rejects connection"*) echo "PROOF | $ROLE no longer opens a session over TCP: $(printf '%s' "$g1" | cut -c1-120)";;
    *) echo "PROOF | FAIL | no verdict on a session of $ROLE: $g1"; exit 5;;
  esac
  echo "REMOVED | $ROLE on $CONTAINER at $(date -u +%Y-%m-%dT%H:%M:%SZ) | access list of the cap: $([ "$CAPPED" = "1" ] && echo "$(access_list)" || echo "not concerned (no cap)")"
  exit 0
fi

# ---- 1. the group role ------------------------------------------------------------------------
if [ "$fleet" = "absent" ]; then
  echo "INFO | creating the group role store_fleet (NOLOGIN)"
  must_sock "the creation of the group role store_fleet" "CREATE ROLE store_fleet NOLOGIN;" || exit 3
else
  echo "INFO | the group role store_fleet already exists: its rights are re-asserted"
fi
# The rights are re-asserted in BOTH cases: a group created before a table existed, or before a
# migration, must still carry them. Measured on 2026-12-11: such a group held 0/4 DML rights.
must_db "USAGE on the schema for store_fleet"                 "GRANT USAGE ON SCHEMA public TO store_fleet;" || exit 3
must_db "the table rights for store_fleet"                    "GRANT SELECT,INSERT,UPDATE,DELETE ON ALL TABLES IN SCHEMA public TO store_fleet;" || exit 3
must_db "the sequence rights for store_fleet"                 "GRANT USAGE,SELECT ON ALL SEQUENCES IN SCHEMA public TO store_fleet;" || exit 3
# The tables created LATER (by the migrations, run as store_admin) must carry the same rights.
must_db "the default table rights for store_fleet"            "ALTER DEFAULT PRIVILEGES FOR ROLE store_admin IN SCHEMA public GRANT SELECT,INSERT,UPDATE,DELETE ON TABLES TO store_fleet;" || exit 3
must_db "the default sequence rights for store_fleet"         "ALTER DEFAULT PRIVILEGES FOR ROLE store_admin IN SCHEMA public GRANT USAGE,SELECT ON SEQUENCES TO store_fleet;" || exit 3
# The shared role keeps its own rights AND becomes a member while it exists: nothing changes for it.
if [ "$(sock_q "select count(*) from pg_roles where rolname='unified_store'")" = "1" ]; then
  must_db "the membership of unified_store in store_fleet"    "GRANT store_fleet TO unified_store;" || exit 3
  echo "INFO | store_fleet holds the DML rights; unified_store is a member"
else
  echo "INFO | store_fleet holds the DML rights; the shared role unified_store no longer exists: no membership to add"
fi

# ---- 2. the seat role -------------------------------------------------------------------------
pw="$(docker exec "$CONTAINER" bash -c 'od -An -tx1 -N32 /dev/urandom | tr -d " \n"' 2>/dev/null | tr -d '\r\n')"
printf '%s' "$pw" | grep -qE '^[0-9a-f]{64}$' || { echo "STOP | the generator did not return 32 bytes of hex - no seat role was created"; unset pw; exit 3; }
# The statement carries a password: the server must not log it, whatever its setting. If the
# statement FAILS, the server logs its text (log_min_error_statement) - but a password of a
# statement that failed is in force nowhere.
err="$(printf "SET log_statement = 'none'; SET log_min_duration_statement = -1; CREATE ROLE %s LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD '%s';\n" "$ROLE_SQL" "$pw" \
  | docker exec -i "$CONTAINER" psql -X -q -At -v ON_ERROR_STOP=1 -h /var/run/postgresql -U store_admin -d postgres 2>&1)"; rc=$?
if [ "$rc" -ne 0 ]; then
  echo "STOP | the seat role was NOT created (rc=$rc): $(printf '%s' "$err" | sed "s/$pw/<redacted>/g" | head -n 1 | cut -c1-160)"
  unset pw err; exit 3
fi
[ -z "$err" ] || echo "INFO | the server said, and it is not a failure (password redacted): $(printf '%s' "$err" | sed "s/$pw/<redacted>/g" | head -n 1 | cut -c1-160)"
unset err
must_db "the membership of the seat role in store_fleet" "GRANT store_fleet TO $ROLE_SQL;" || { undo_seat; unset pw; exit 4; }

# ---- 3. its place on the access list of the cap -----------------------------------------------
LISTED=0
if [ "$LIST_IN_HBA" = "1" ]; then
  echo "--- access list of the #5072 (b) cap: adding $ROLE"
  # shellcheck disable=SC2086
  PG_PROBE_PASSWORD="$pw" bash "$HBA_SCRIPT" --apply --allow-role "$ROLE" --probe-role "$ROLE" $(hba_args)
  rc=$?
  case "$rc" in
    0) LISTED=1;;
    5) echo "STOP | the cap script stopped with its OWN undo failed (exit 5): $ROLE is left in place - a human must look at the access list"
       unset pw; exit 5;;
    *) echo "STOP | the role could not be added to the access list (exit $rc): this run is undone"
       undo_seat; unset pw; exit 4;;
  esac
fi

# ---- 4. proofs ---------------------------------------------------------------------------------
fail=0
attrs="$(sock_q "select 'role='||rolname||' super='||rolsuper||' createdb='||rolcreatedb||' createrole='||rolcreaterole||' replication='||rolreplication||' bypassrls='||rolbypassrls||' login='||rolcanlogin from pg_roles where rolname='$ROLE'")"
echo "PROOF | $attrs"
case "$attrs" in
  "role=$ROLE super=false createdb=false createrole=false replication=false bypassrls=false login=true"*) echo "PROOF | the seat role has no administration right";;
  *) echo "PROOF | FAIL | unexpected attributes: $attrs"; fail=1;;
esac
member="$(sock_q "select count(*) from pg_auth_members am join pg_roles g on g.oid=am.roleid join pg_roles m on m.oid=am.member where g.rolname='store_fleet' and m.rolname='$ROLE'")"
if [ "$member" = "1" ]; then echo "PROOF | the seat role is a member of store_fleet"; else echo "PROOF | FAIL | the seat role is not a member of store_fleet"; fail=1; fi

PROBE_PATH=""
for p in own-ip loopback; do
  wrong="$(session "definitely-not-the-password-000000000000" "$DB" "$p" "select 1")"
  case "$wrong" in
    *"password authentication failed"*) PROBE_PATH="$p"; echo "PROOF | the TCP path is password-protected ($p: a wrong password is refused)"; break;;
    *"no pg_hba.conf entry"*|*"rejects connection"*) echo "PROOF | note | $p refuses the role before the password (access list)";;
    *) echo "PROOF | note | $p accepts any password (trust): it cannot carry a proof";;
  esac
done
if [ -z "$PROBE_PATH" ]; then
  echo "PROOF | FAIL | no password-protected TCP path was found: the session cannot be proven"
  fail=1
else
  out="$(session "$pw" "$DB" "$PROBE_PATH" "select 1")"
  case "$(printf '%s\n' "$out" | head -n 1)" in
    1) echo "PROOF | the seat role opens a session over TCP with its password ($PROBE_PATH)";;
    *) echo "PROOF | FAIL | the seat role could not open a session: $out"; fail=1;;
  esac
  # An administration statement, proved by its refusal. The attempt is harmless: it fails.
  deny="$(session "$pw" postgres "$PROBE_PATH" "create database seat_must_not_create")"
  case "$deny" in
    *"must be superuser"*|*"permission denied"*|*"not permitted"*|*"no pg_hba.conf entry"*|*"rejects connection"*) echo "PROOF | the seat role cannot create a database (refused)";;
    *) echo "PROOF | FAIL | the seat role was not refused an administration statement: $deny"; fail=1;;
  esac
  # A real read on a real table, with the seat's own credentials: the right is effective.
  first_table="$(db_q "select c.relname from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='public' and c.relkind='r' order by c.relname limit 1")"
  if [ -n "$first_table" ]; then
    read_out="$(session "$pw" "$DB" "$PROBE_PATH" "select count(*) from \"$first_table\"")"
    case "$(printf '%s\n' "$read_out" | head -n 1)" in
      [0-9]*) echo "PROOF | the seat role reads a real table ($first_table) with its own credentials";;
      *) echo "PROOF | FAIL | the seat role could not read $first_table: $read_out"; fail=1;;
    esac
    n_dml="$(db_q "select count(*) from information_schema.role_table_grants where grantee='store_fleet' and table_name='$first_table' and privilege_type in ('SELECT','INSERT','UPDATE','DELETE')")"
    if [ "${n_dml:-0}" -ge 4 ]; then echo "PROOF | the seat role holds SELECT, INSERT, UPDATE and DELETE on $first_table (through store_fleet)"
    else echo "PROOF | FAIL | store_fleet holds ${n_dml:-0}/4 DML rights on $first_table"; fail=1; fi
  else
    echo "INFO | no ordinary table in schema public: the read proof is skipped"
  fi
fi

if [ "$fail" -ne 0 ]; then
  echo "STOP | a proof failed: this run is undone"
  if [ "$LISTED" != "1" ]; then undo_seat; unset pw; exit 4; fi
  # The password of the role is passed to the cap script: the role works now and must be
  # refused after, so the cap script compares before and after on THAT role.
  # shellcheck disable=SC2086
  PG_PROBE_PASSWORD="$pw" bash "$HBA_SCRIPT" --apply --drop-role "$ROLE" --probe-role "$ROLE" $(hba_args); rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "UNDO | FAIL | $ROLE is still on the access list of the cap (exit $rc): a human must run the cap script with --drop-role $ROLE"
    undo_seat && true
    unset pw; exit 5
  fi
  undo_seat; unset pw; exit 4
fi

# ---- 5. the password, handed over once: a new file, nothing else -------------------------------
# A role whose password was NOT handed over is of no use to anyone: this run is then undone,
# completely. No role is ever left with a password that nobody knows.
if ! ( umask 077; printf '# Seat credentials for the unified conversation store (#5072 option (c), step 2)\n# Server: pg.myia.io port 5432 (resolve the name, never an address) - database: %s\nPGUSER=%s\nPGPASSWORD=%s\n' "$DB" "$ROLE" "$pw" > "$STORE_IN" ) 2>/dev/null \
   || ! grep -qE "^PGPASSWORD=$pw\$" "$STORE_IN" 2>/dev/null; then
  echo "STOP | the password could not be written to $STORE_IN as expected: this run is undone"
  if [ "$LISTED" = "1" ]; then
    # shellcheck disable=SC2086
    PG_PROBE_PASSWORD="$pw" bash "$HBA_SCRIPT" --apply --drop-role "$ROLE" --probe-role "$ROLE" $(hba_args); rc=$?
    [ "$rc" -eq 0 ] || echo "UNDO | FAIL | $ROLE is still on the access list of the cap (exit $rc): a human must run the cap script with --drop-role $ROLE"
  fi
  undo_seat && true
  unset pw; exit 4
fi
echo "PASS | handed over | $STORE_IN holds PGUSER and PGPASSWORD for $ROLE (new file, mode 600, $IGNORED)"
unset pw
echo "CREATED | $ROLE on $CONTAINER at $(date -u +%Y-%m-%dT%H:%M:%SZ) | access list of the cap: $([ "$LISTED" = "1" ] && echo "on it" || echo "not concerned (no cap)")"
exit 0
