#!/usr/bin/env bash
# rehearse-create-seat-role.sh - the rehearsal of create-seat-role.sh for one or more seat names,
# on a throwaway PostgreSQL 18 that carries the production schema.
#
# What it proves, before a seat role is created in the production store:
#   1. --check says the run would act (read-only) for each seat name;
#   2. the creation passes every proof of the tool (shape of the role, membership in store_fleet,
#      password-protected TCP path, refusal of CREATE DATABASE, DML through the group role);
#   3. --remove leaves nothing behind, and --remove-group neither.
#
# What it does NOT prove: anything about the production volume or the production sessions. The
# production run is a separate one, with --check first. The only read on production is ONE
# `pg_dump --schema-only` (no data, no role password).
#
# usage: bash myia_postgres/scripts/security/rehearse-create-seat-role.sh --seat <machine>.<workspace> [--seat ...]
#          [--container NAME] [--host-port N]
#   --seat         the seat the way create-seat-role.sh wants it (WITHOUT the "seat." prefix)
#   --container    the throwaway's name (default pg-reh-seats); never postgres_production
#   --host-port    the port the throwaway publishes for the tool's TCP proofs (default 56000; on
#                  Windows a range kept aside by Hyper-V refuses the bind: read the failure line)
# exit 0 = every step passed on every seat ; 1 = a step failed ; 2 = usage or a refused start
set -uo pipefail
export MSYS_NO_PATHCONV=1      # Git Bash would rewrite container paths into Windows paths

HERE="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
TOOL="$HERE/create-seat-role.sh"
IMAGE="postgres:18-trixie"
NAME="pg-reh-seats"
PORT="56000"
SEATS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --seat)       SEATS+=("${2:-}"); shift 2;;
    --container)  NAME="${2:-}"; shift 2;;
    --host-port)  PORT="${2:-}"; shift 2;;
    -h|--help)    sed -n '2,/^set -uo pipefail/p' "$0" | sed '$d'; exit 0;;
    *) echo "usage: $0 --seat <machine>.<workspace> [--seat ...] [--container NAME] [--host-port N]" >&2; exit 2;;
  esac
done
[ "${#SEATS[@]}" -gt 0 ] || { echo "REFUSED | --seat is mandatory, at least once" >&2; exit 2; }
case "$NAME" in postgres_production) echo "REFUSED | $NAME is the production container: this is a rehearsal" >&2; exit 2;; esac
if docker inspect "$NAME" >/dev/null 2>&1; then echo "REFUSED | a container named $NAME already exists" >&2; exit 2; fi
for s in "${SEATS[@]}"; do
  case "$s" in
    seat.*) echo "REFUSED | --seat wants <machine>.<workspace> WITHOUT the prefix: the tool adds 'seat.' itself (got '$s')" >&2; exit 2;;
    *[!a-zA-Z0-9._-]*) echo "REFUSED | --seat wants letters, digits, dot, underscore or dash only (got '$s')" >&2; exit 2;;
  esac
done

if command -v cygpath >/dev/null 2>&1; then ROOT="$(cygpath -am "$HERE/../../..")"; else ROOT="$(cd "$HERE/../../.." && pwd)"; fi
SCRATCH="$ROOT/.tmp/reh-seats-$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$SCRATCH" || { echo "REFUSED | $SCRATCH could not be created" >&2; exit 2; }
FILES=()
FAIL=0
cleanup() {   # the throwaway goes, and every file of the rehearsal with it (they hold throwaway passwords)
  local rc=$?
  if [ "$rc" -ne 0 ] && docker inspect "$NAME" >/dev/null 2>&1; then
    echo "--- journal of $NAME (last 25 lines):"; docker logs --tail 25 "$NAME" 2>&1 | cut -c1-240
  fi
  docker rm -f -v "$NAME" >/dev/null 2>&1 || true
  for f in ${FILES[@]+"${FILES[@]}"}; do rm -f "$f"; done
  rm -f "$SCRATCH/schema.sql" "$SCRATCH/schema.err"
  rmdir "$SCRATCH" 2>/dev/null || true
}
trap cleanup EXIT

# ---- the production schema (read-only, no data) -----------------------------------------------
docker exec postgres_production pg_dump -U store_admin -d unified_store --schema-only > "$SCRATCH/schema.sql" 2>"$SCRATCH/schema.err"
if [ ! -s "$SCRATCH/schema.sql" ] || [ -s "$SCRATCH/schema.err" ]; then
  echo "FAIL | the production schema could not be read ($(wc -c < "$SCRATCH/schema.sql" 2>/dev/null) bytes; $(head -c 200 "$SCRATCH/schema.err"))"; FAIL=$((FAIL+1)); exit 1
fi
echo "INFO | production schema: $(wc -c < "$SCRATCH/schema.sql") bytes, $(grep -c '^CREATE TABLE' "$SCRATCH/schema.sql") tables"

# ---- the throwaway ----------------------------------------------------------------------------
# A random password for its superuser: the published port asks for one. It is passed by the
# environment, never on a command line, and dies with the container.
export POSTGRES_PASSWORD="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
docker run -d --name "$NAME" -p "${PORT}:5432" -e POSTGRES_USER=store_admin -e POSTGRES_DB=unified_store -e POSTGRES_PASSWORD "$IMAGE" >/dev/null \
  || { echo "FAIL | the throwaway $NAME could not be started on port $PORT. On Windows a range that Hyper-V keeps aside refuses the bind (\"access a socket in a way forbidden by its access permissions\"): read \`netsh interface ipv4 show excludedportrange protocol=tcp\` and give another one with --host-port (measured 01/01: 55364-55863 kept aside, 55452 of the 26/12 rehearsal included)"; FAIL=$((FAIL+1)); exit 1; }
q() { docker exec -i "$NAME" psql -X -q -At -v ON_ERROR_STOP=1 -h /var/run/postgresql -U store_admin -d unified_store "$@"; }
# The image starts a temporary server during its init (socket only): the TCP path is what tells
# the final server (measured 26/12: a psql run right after pg_isready met "shutting down").
ready=0
for i in $(seq 1 60); do
  if docker exec -e PGPASSWORD="$POSTGRES_PASSWORD" "$NAME" psql -X -q -At -h 127.0.0.1 -U store_admin -d unified_store -c 'select 1' 2>/dev/null | grep -qx 1; then ready=1; break; fi
  sleep 1
done
[ "$ready" = 1 ] || { echo "FAIL | the throwaway $NAME never answered on TCP after 60 s"; FAIL=$((FAIL+1)); exit 1; }
echo "INFO | throwaway $NAME ready on port $PORT after ${i} s"

# The dump carries the GRANTs to the group role: it has to exist first, with the shared account in it.
q -c 'CREATE ROLE store_fleet NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE;' >/dev/null \
  && q -c 'CREATE ROLE unified_store NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE IN ROLE store_fleet;' >/dev/null \
  && q -f - < "$SCRATCH/schema.sql" >/dev/null 2>"$SCRATCH/schema.err"
if [ -s "$SCRATCH/schema.err" ]; then
  echo "FAIL | the production schema did not load into the throwaway:"; head -n 5 "$SCRATCH/schema.err" | cut -c1-240; FAIL=$((FAIL+1)); exit 1
fi
echo "INFO | schema loaded: $(q -c "select count(*) from pg_tables where schemaname='public'") tables, $(q -c "select count(*) from information_schema.role_table_grants where grantee in ('store_fleet','unified_store')") grants to the fleet roles"

# ---- one seat after another -------------------------------------------------------------------
step() {   # $1 = label, $2 = seat, $3 = with the tool's proofs (0/1), rest = the command
  local label="$1" seat="$2" proofs="$3" out rc; shift 3
  out="$("$@" 2>&1)"; rc=$?
  if [ "$rc" -eq 0 ]; then
    if [ "$proofs" = 1 ]; then
      # The tool decides every proof on the exit code alone and prints its proofs (PROOF |) and
      # its hand-over (the one PASS line). 9 proofs and 1 hand-over on 01/01, per seat.
      printf 'PASS | %-26s | %-13s | exit 0 | %s proofs, %s hand-over line, %s STOP line\n' "$seat" "$label" "$(printf '%s\n' "$out" | grep -c '^PROOF |')" "$(printf '%s\n' "$out" | grep -c '^PASS | handed over')" "$(printf '%s\n' "$out" | grep -c '^STOP |')"
    else
      printf 'PASS | %-26s | %-13s | exit 0\n' "$seat" "$label"
    fi
  else
    printf 'FAIL | %-26s | %-13s | exit %s\n' "$seat" "$label" "$rc"; printf '%s\n' "$out" | cut -c1-300; FAIL=$((FAIL+1))
  fi
}
absent() { [ "$(q -c "select count(*) from pg_roles where rolname='$1'")" = 0 ]; }

for s in "${SEATS[@]}"; do
  env="$SCRATCH/seat-$s.env"
  FILES+=("$env" "$env.pending")
  step "check"      "$s" 0 bash "$TOOL" --seat "$s" --check --store-in "$env" --container "$NAME" --host-port "$PORT"
  step "create"     "$s" 1 bash "$TOOL" --seat "$s" --store-in "$env" --container "$NAME" --host-port "$PORT"
  [ -f "$env" ] || { echo "FAIL | $s | create left no file at the announced place"; FAIL=$((FAIL+1)); }
  step "remove"     "$s" 0 bash "$TOOL" --seat "$s" --remove --container "$NAME" --host-port "$PORT"
  if absent "seat.$s"; then echo "PASS | $s | role absent after --remove"; else echo "FAIL | $s | role still there after --remove"; FAIL=$((FAIL+1)); fi
done
step "remove-group" "-" 0 bash "$TOOL" --remove-group --container "$NAME" --host-port "$PORT"
echo "INFO | roles left in the throwaway: $(q -c 'select string_agg(rolname, chr(32) order by rolname) from pg_roles')"

if [ "$FAIL" -eq 0 ]; then echo "REHEARSAL PASSED | ${#SEATS[@]} seat(s): $(printf '%s ' "${SEATS[@]}")| every step exit 0"; exit 0; fi
echo "REHEARSAL FAILED | $FAIL step(s) failed | ${#SEATS[@]} seat(s)"; exit 1
