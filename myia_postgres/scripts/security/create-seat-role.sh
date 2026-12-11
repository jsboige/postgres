#!/usr/bin/env bash
# #5072 option (c) step 2 - creates the nominative role of ONE seat.
#
#   bash myia_postgres/scripts/security/create-seat-role.sh --seat <machine>.<workspace> \
#        [--container NAME] [--db NAME] [--env-file PATH] [--print-password]
#
#   bash myia_postgres/scripts/security/create-seat-role.sh --seat-path <machine>:<workspace path> ...
#
# --seat-path takes the workspace the way the seats know it ("d:/roo-extensions") and turns it
# into a valid role name ("myia-ai-01.d-roo-extensions"): the letters, the digits, the dot, the
# dash and the underscore are kept, every other character becomes a dash, and the result is
# lowercased. The transformation is printed, so the seat can read back the name it must use.
#
# What it does, in order:
#   1. creates the group role store_fleet (NOLOGIN) if it is absent, and moves the DML rights
#      of the store onto it; the seats' shared role becomes a member, so nothing changes for them;
#   2. creates the seat role: LOGIN, NOSUPERUSER, NOCREATEDB, NOCREATEROLE, NOREPLICATION,
#      NOBYPASSRLS, member of store_fleet, with a password taken from the operating system's
#      generator (32 bytes of /dev/urandom);
#   3. PROVES the role: it opens a session over TCP to the store database, it reads a real table
#      and holds the write right on it, and it cannot do administration.
#
# The password NEVER goes to a dashboard, an issue, a message or a log. With --print-password it
# is printed ONCE on the standard output, and it is the operator's responsibility to carry it to
# the seat through the channel agreed with roo-extensions (RooSync GDrive). Without that flag,
# the password is written to the env file given by --env-file, which must be git-ignored.
#
# exit 0 = the role exists and is proven
#      2 = usage
#      3 = refused (precondition): nothing was created
#      4 = the role was created but the proof failed
set -uo pipefail
export MSYS_NO_PATHCONV=1      # Git Bash would rewrite container paths into Windows paths

HERE="$(dirname "$0")"
REPO_ROOT="$(dirname "$(dirname "$(dirname "$HERE")")")"   # no cd: the shell discipline forbids it in a compound command
SEAT=""
SEAT_PATH=""
CONTAINER="postgres_production"
DB="unified_store"
ENV_FILE="$REPO_ROOT/myia_postgres/.env"
PRINT=0
while [ $# -gt 0 ]; do
  case "$1" in
    --seat)           SEAT="${2:-}"; shift;;
    --seat-path)      SEAT_PATH="${2:-}"; shift;;
    --container)      CONTAINER="${2:-}"; shift;;
    --db)             DB="${2:-}"; shift;;
    --env-file)       ENV_FILE="${2:-}"; shift;;
    --print-password) PRINT=1;;
    *) echo "usage: $0 --seat <machine>.<workspace> | --seat-path <machine>:<workspace path> [--container NAME] [--db NAME] [--env-file PATH] [--print-password]"; exit 2;;
  esac
  shift
done
if [ -n "$SEAT_PATH" ]; then
  [ -z "$SEAT" ] || { echo "REFUSED | --seat and --seat-path are exclusive"; exit 2; }
  machine="${SEAT_PATH%%:*}"
  path="${SEAT_PATH#*:}"
  [ -n "$machine" ] && [ -n "$path" ] && [ "$machine" != "$SEAT_PATH" ] \
    || { echo "REFUSED | --seat-path wants <machine>:<workspace path> (the colon is the separator)"; exit 2; }
  # Every character that is not a letter, a digit, the dot, the dash or the underscore becomes
  # a dash; then the runs of dashes are collapsed and the ends trimmed.
  slug="$(printf '%s' "$path" | tr 'A-Z' 'a-z' | sed -e 's/[^a-z0-9._-]/-/g' -e 's/--*/-/g' -e 's/^-//' -e 's/-$//')"
  SEAT="$machine.$slug"
  echo "NAME | seat path $SEAT_PATH becomes the role seat.$SEAT"
fi
[ -n "$SEAT" ] || { echo "REFUSED | --seat (or --seat-path) is mandatory"; exit 2; }
case "$SEAT" in
  *[!a-zA-Z0-9._-]*) echo "REFUSED | the seat name may only hold letters, digits, dot, dash and underscore"; exit 2;;
esac
case "$SEAT" in
  pg_*|*[!a-zA-Z0-9._-]*) echo "REFUSED | the prefix pg_ is reserved by PostgreSQL"; exit 2;;
esac
ROLE="seat.$SEAT"
# The role name holds dots and dashes: in SQL it must be a quoted identifier.
# The charset checked above forbids the double quote, so the quoting is safe.
ROLE_SQL="\"$ROLE\""

sock_q() { docker exec "$CONTAINER" psql -X -q -At -v ON_ERROR_STOP=1 -h /var/run/postgresql -U store_admin -d postgres -c "$1" 2>&1; }
db_q()   { docker exec "$CONTAINER" psql -X -q -At -v ON_ERROR_STOP=1 -h /var/run/postgresql -U store_admin -d "$DB" -c "$1" 2>&1; }

# ---- preconditions -------------------------------------------------------------------------
[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" = "true" ] || { echo "REFUSED | container $CONTAINER is not running"; exit 3; }
adm="$(sock_q "select coalesce((select 'role='||rolname||' super='||rolsuper||' login='||rolcanlogin from pg_roles where rolname='store_admin'),'absent')")"
case "$adm" in
  "role=store_admin super=true login=true"*) ;;
  *) echo "REFUSED | the administration role must be a login superuser (got: $adm)"; exit 3;;
esac
existing="$(sock_q "select coalesce((select 'role='||rolname||' super='||rolsuper from pg_roles where rolname='$ROLE'),'absent')")"
case "$existing" in
  "role=$ROLE super=false"*) echo "REFUSED | the role $ROLE already exists (nothing changed)"; exit 3;;
  absent) : ;;
  *) echo "REFUSED | $ROLE exists with an unexpected shape: $existing"; exit 3;;
esac

# ---- 1. the group role ---------------------------------------------------------------------
if [ "$(sock_q "select count(*) from pg_roles where rolname='store_fleet'")" = "0" ]; then
  echo "INFO | creating the group role store_fleet (NOLOGIN)"
  sock_q "CREATE ROLE store_fleet NOLOGIN;" >/dev/null
else
  echo "INFO | the group role store_fleet already exists: its rights are re-asserted"
fi
# The rights are re-asserted in BOTH cases: a group created earlier (before a table existed,
# or before a migration) must still carry them. Measured on 2026-12-11: a group created in a
# previous run held 0/4 DML rights on a table created afterwards.
db_q "GRANT USAGE ON SCHEMA public TO store_fleet;" >/dev/null
db_q "GRANT SELECT,INSERT,UPDATE,DELETE ON ALL TABLES IN SCHEMA public TO store_fleet;" >/dev/null
db_q "GRANT USAGE,SELECT ON ALL SEQUENCES IN SCHEMA public TO store_fleet;" >/dev/null
# The tables created LATER (by the migrations, run as store_admin) must carry the same rights:
# without this, a new table is invisible to every seat.
db_q "ALTER DEFAULT PRIVILEGES FOR ROLE store_admin IN SCHEMA public GRANT SELECT,INSERT,UPDATE,DELETE ON TABLES TO store_fleet;" >/dev/null
db_q "ALTER DEFAULT PRIVILEGES FOR ROLE store_admin IN SCHEMA public GRANT USAGE,SELECT ON SEQUENCES TO store_fleet;" >/dev/null
# The seats' shared role keeps its own rights AND becomes a member: nothing changes for it.
db_q "GRANT store_fleet TO unified_store;" >/dev/null
echo "INFO | store_fleet holds the DML rights; unified_store is a member"

# ---- 2. the seat role ----------------------------------------------------------------------
pw="$(docker exec "$CONTAINER" bash -c 'od -An -tx1 -N32 /dev/urandom | tr -d " \n"' 2>/dev/null | tr -d '\r\n')"
printf '%s' "$pw" | grep -qE '^[0-9a-f]{64}$' || { echo "STOP | the generator did not return 32 bytes of hex - nothing was created"; exit 3; }
err="$(printf "CREATE ROLE %s LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD '%s';\n" "$ROLE_SQL" "$pw" \
  | docker exec -i "$CONTAINER" psql -X -q -At -v ON_ERROR_STOP=1 -h /var/run/postgresql -U store_admin -d postgres 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] || [ -n "$err" ]; then
  echo "STOP | the role was NOT created (rc=$rc): $(printf '%s' "$err" | sed "s/$pw/<redacted>/g" | head -n 1 | cut -c1-140)"
  exit 3
fi
db_q "GRANT store_fleet TO $ROLE_SQL;" >/dev/null

# ---- 3. proofs -----------------------------------------------------------------------------
fail=0
attrs="$(sock_q "select 'role='||rolname||' super='||rolsuper||' createdb='||rolcreatedb||' createrole='||rolcreaterole||' replication='||rolreplication||' bypassrls='||rolbypassrls||' login='||rolcanlogin from pg_roles where rolname='$ROLE'")"
echo "PROOF | $attrs"
case "$attrs" in
  "role=$ROLE super=false createdb=false createrole=false replication=false bypassrls=false login=true"*) echo "PROOF | the seat role has no administration right";;
  *) echo "PROOF | FAIL | unexpected attributes: $attrs"; fail=1;;
esac

member="$(sock_q "select count(*) from pg_auth_members am join pg_roles g on g.oid=am.roleid join pg_roles m on m.oid=am.member where g.rolname='store_fleet' and m.rolname='$ROLE'")"
[ "$member" = "1" ] && echo "PROOF | the seat role is a member of store_fleet" || { echo "PROOF | FAIL | the seat role is not a member of store_fleet"; fail=1; }

# The proof of the session itself: the password, over TCP, on the store database.
# ANTI-VACUOUS GUARD: a path that answers "authenticated" to ANY password proves nothing.
# The hba file of a fresh image carries "host all all 127.0.0.1/32 trust", and a trust rule
# wins over the scram rule that follows it (first match wins). So the path is CHOSEN BY
# MEASUREMENT, never assumed: a deliberately wrong password must come back refused, otherwise
# the path carries no proof. Two candidates: the container's own address (the way an outside
# client reaches the server) and 127.0.0.1 inside the container.
tcp_session() {   # $1 = password, $2 = path (own-ip | loopback) -> prints the server's answer
  printf '%s\n' "$1" | docker exec -i "$CONTAINER" sh -c \
    'IFS= read -r PGPASSWORD; export PGPASSWORD; case "$3" in loopback) IP=127.0.0.1;; *) IP=$(hostname -i 2>/dev/null | tr " " "\n" | grep -v "^127\." | head -n 1); [ -n "$IP" ] || IP=127.0.0.1;; esac; PGCONNECT_TIMEOUT=8 psql -h "$IP" -p 5432 -U "$1" -d "$2" -tAc "select 1" 2>&1' \
    sh "$ROLE" "$DB" "$2" | tr -d '\r' | head -n 2
}
PROBE_PATH=""
for p in own-ip loopback; do
  wrong="$(tcp_session "definitely-not-the-password-000000000000" "$p")"
  case "$wrong" in
    *"password authentication failed"*) PROBE_PATH="$p"; echo "PROOF | the TCP path is password-protected ($p: a wrong password is refused)"; break;;
    *) echo "PROOF | note | $p accepts any password (trust): it cannot carry a proof";;
  esac
done
if [ -z "$PROBE_PATH" ]; then
  echo "PROOF | FAIL | no password-protected TCP path was found: the role cannot be proven"
  fail=1
else
  out="$(tcp_session "$pw" "$PROBE_PATH")"
  case "$out" in
    1) echo "PROOF | the seat role opens a session over TCP with its password ($PROBE_PATH)";;
    *) echo "PROOF | FAIL | the seat role could not open a session: $out"; fail=1;;
  esac

  # The administration right, proved by its refusal: a seat role must NOT be able to create a
  # database. The attempt is harmless - it fails, and nothing is created.
  admdeny="$(printf '%s\n' "$pw" | docker exec -i "$CONTAINER" sh -c \
    'IFS= read -r PGPASSWORD; export PGPASSWORD; case "$4" in loopback) IP=127.0.0.1;; *) IP=$(hostname -i 2>/dev/null | tr " " "\n" | grep -v "^127\." | head -n 1); [ -n "$IP" ] || IP=127.0.0.1;; esac; PGCONNECT_TIMEOUT=8 psql -h "$IP" -p 5432 -U "$1" -d postgres -tAc "create database seat_must_not_create" 2>&1' \
    sh "$ROLE" "$DB" "$PROBE_PATH" | tr -d '\r' | head -n 2)"
  case "$admdeny" in
    *"must be superuser"*|*"permission denied"*|*"not permitted"*) echo "PROOF | the seat role cannot create a database (administration refused)";;
    *) echo "PROOF | FAIL | the seat role was not refused the administration right: $admdeny"; fail=1;;
  esac
fi

n_tables="$(db_q "select count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='public' and c.relkind='r'")"
n_dml="$(db_q "select count(*) from information_schema.role_table_grants where grantee='store_fleet' and privilege_type in ('SELECT','INSERT','UPDATE','DELETE')")"
echo "INFO | store_fleet holds $n_dml DML rights over $n_tables tables"

# A real read on a real table, with the seat's own credentials: proves the right is effective,
# not merely declared. The write right is checked on the grant list (an INSERT would write
# into the store: it is not done here).
first_table="$(db_q "select c.relname from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='public' and c.relkind='r' order by c.relname limit 1")"
if [ -n "$first_table" ] && [ -n "$PROBE_PATH" ]; then
  read_out="$(printf '%s\n' "$pw" | docker exec -i "$CONTAINER" sh -c \
    'IFS= read -r PGPASSWORD; export PGPASSWORD; case "$4" in loopback) IP=127.0.0.1;; *) IP=$(hostname -i 2>/dev/null | tr " " "\n" | grep -v "^127\." | head -n 1); [ -n "$IP" ] || IP=127.0.0.1;; esac; PGCONNECT_TIMEOUT=8 psql -h "$IP" -p 5432 -U "$1" -d "$2" -tAc "select count(*) from \"$3\"" 2>&1' \
    sh "$ROLE" "$DB" "$first_table" "$PROBE_PATH" | tr -d '\r' | head -n 2)"
  case "$read_out" in
    [0-9]*) echo "PROOF | the seat role reads a real table ($first_table) with its own credentials";;
    *) echo "PROOF | FAIL | the seat role could not read $first_table: $read_out"; fail=1;;
  esac
  seat_dml="$(db_q "select count(*) from information_schema.role_table_grants where grantee='store_fleet' and table_name='$first_table' and privilege_type in ('SELECT','INSERT','UPDATE','DELETE')")"
  [ "$seat_dml" -ge 4 ] && echo "PROOF | the seat role holds SELECT/INSERT/UPDATE/DELETE on $first_table" \
    || { echo "PROOF | FAIL | the seat role holds $seat_dml/4 DML rights on $first_table"; fail=1; }
else
  echo "INFO | the read proof is skipped (no ordinary table in public, or no protected path)"
fi

if [ "$fail" -ne 0 ]; then
  echo "STOP | a proof failed - the role is left in place (it is harmless: it is not in the pg_hba list yet); fix and rerun"
  unset pw
  exit 4
fi

# ---- 4. where the password goes ------------------------------------------------------------
if [ "$PRINT" = "1" ]; then
  echo "PASSWORD | $pw"
  echo "NOTE | carry it to the seat through the agreed channel; it is not printed again."
else
  [ -f "$ENV_FILE" ] || { echo "STOP | the seat role is created but there is no env file to store the password in ($ENV_FILE)"; unset pw; exit 4; }
  git -C "$REPO_ROOT" check-ignore -q -- "$ENV_FILE" 2>/dev/null || { echo "STOP | $ENV_FILE is not ignored by git: the password would be committable"; unset pw; exit 4; }
  key="SEAT_PASSWORD_${ROLE//./_}"
  tmp="$REPO_ROOT/.tmp/env-seat.$$.tmp"
  ( umask 077; { grep -v -E "^$key=" "$ENV_FILE" | tr -d '\r'; printf '%s=%s\n' "$key" "$pw"; } > "$tmp" ) || { echo "STOP | cannot write the temporary file"; unset pw; exit 4; }
  mv -f "$tmp" "$ENV_FILE" || { rm -f "$tmp"; echo "STOP | the rename over the env file failed"; unset pw; exit 4; }
  echo "PASS | stored | $ENV_FILE now holds $key (64 hex chars, git-ignored)"
fi

unset pw
echo "CREATED | $ROLE on $CONTAINER at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "NEXT | add the role to the access list: bash apply-5072-step2-hba.sh --allow-role $ROLE"
exit 0
