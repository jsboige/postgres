#!/usr/bin/env bash
# Rehearsal of two reload-only observability settings, on a THROWAWAY container.
# The production store is never addressed here: the only container this script
# creates or names is pg-reh-obs (guarded below), and it reads no path, port or
# account of postgres_production. Its only look at production is a read-only
# state probe before and after, to show "untouched".
#
#   A.  ALTER SYSTEM x2 + pg_reload_conf(): apply, verify, roll back
#   B.  what a blocked statement writes in the server log, with the default
#       settings (B0) and with the two settings (B1). The statements go through
#       the real driver, values bound, the way the fleet's client sends them.
#   C.  what a SIGTERM sent from outside does to ONE server process
#
# Rule of the lane (since 2026-12-11): nothing is applied to production without a
# rehearsal. Run this before every apply or rollback, and read the PASS/FAIL lines.
# Procedure: myia_postgres/docs/observability-settings.md
#
#   bash myia_postgres/scripts/monitoring/rehearse-observability-settings.sh
#
# Needs Git Bash (docker, node, cygpath) and the pg module of the mcps checkout.
#   REH_PORT    host port bound to 127.0.0.1 for the throwaway   (default 55439)
#   PG_MODULE   path of the pg module (default D:/roo-extensions/mcps/internal/node_modules/pg)
set -u
export MSYS_NO_PATHCONV=1   # Git Bash would rewrite /var/lib/... arguments before docker sees them

C=pg-reh-obs
IMG=postgres:18-trixie
PORT="${REH_PORT:-55439}"
AUTO=/var/lib/postgresql/18/docker/postgresql.auto.conf
export PG_MODULE="${PG_MODULE:-D:/roo-extensions/mcps/internal/node_modules/pg}"
CLIENT="$(cygpath -m "$(dirname "$0")")/rehearse-observability-client.js"

case "$C" in postgres_production) echo "refusing: the rehearsal name is the production name"; exit 9 ;; esac
if [ ! -f "$CLIENT" ]; then echo "client not found: $CLIENT"; exit 8; fi
if [ ! -d "$PG_MODULE" ]; then echo "pg module not found: $PG_MODULE (set PG_MODULE)"; exit 7; fi

FAILS=0
PQ() { docker exec -i "$C" psql -U postgres -d postgres -q -t -A -v ON_ERROR_STOP=1 "$@"; }
SHOW() { PQ -c "select name||'='||setting||' source='||source||' pending_restart='||pending_restart from pg_settings where name in ('log_lock_waits','track_io_timing') order by 1"; }
FILES() { PQ -c "select name||' setting='||setting||' applied='||applied||' error='||coalesce(error,'') from pg_file_settings where name in ('log_lock_waits','track_io_timing') order by 1"; }
VALCOUNT() { docker logs "$C" 2>&1 | grep -c 'VALUE-MUST-NOT-APPEAR'; }
BURST() { docker logs "$C" 2>&1 | grep -E "still waiting|STATEMENT|DETAIL:  parameters|DETAIL:  Process|optimized out|canceling" | cut -c1-230; }
PRODSTATE() { docker inspect -f '{{.Name}} {{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' postgres_production 2>/dev/null; }
log() { printf '%s | %s\n' "$(date -u +%H:%M:%SZ)" "$*"; }
pass() { log "PASS | $*"; }
fail() { log "FAIL | $*"; FAILS=$((FAILS + 1)); }

PROD_BEFORE="$(PRODSTATE)"
log "production before: ${PROD_BEFORE:-not readable}"

docker rm -f -v "$C" >/dev/null 2>&1
docker run -d --name "$C" -e POSTGRES_HOST_AUTH_METHOD=trust -p 127.0.0.1:$PORT:5432 "$IMG" >/dev/null
for i in $(seq 1 60); do
  if docker exec "$C" pg_isready -q -U postgres 2>/dev/null; then break; fi
  sleep 1
done
log "throwaway ready after ${i}s: $(docker exec "$C" psql -U postgres -d postgres -t -A -c 'select version()')"
PQ -c "create table t(id int primary key, x text)" -c "insert into t values (1,'a'),(2,'b')"

log "B0. defaults: a blocked write, then a blocked read behind a table lock, sent by the real driver"
V0=$(VALCOUNT)
node "$CLIENT" "$PORT"; log "client exit=$?"
sleep 1
BURST | tail -6
V1=$(VALCOUNT)
log "occurrences of the bound value in the server log: before B0=$V0, after B0=$V1"
if [ "$V1" = "$V0" ]; then pass "defaults: the bound value is not written"; else fail "defaults: the bound value reached the log"; fi
if docker logs "$C" 2>&1 | grep -q "still waiting"; then fail "defaults: a lock wait was logged (log_lock_waits is off)"; else pass "defaults: a lock wait leaves no trace"; fi

log "A. apply: ALTER SYSTEM x2 + reload"
SHOW
PQ -c "ALTER SYSTEM SET log_lock_waits = on" \
   -c "ALTER SYSTEM SET track_io_timing = on" \
   -c "SELECT pg_reload_conf()"
sleep 2
AFTER="$(SHOW)"; echo "$AFTER"
echo "$(FILES)"
log "postgresql.auto.conf, without comments: [$(docker exec "$C" grep -v '^\s*#' "$AUTO" | sed '/^\s*$/d' | tr '\n' ' ')]"
echo "$AFTER" | grep -q 'log_lock_waits=on source=configuration file pending_restart=false' && pass "log_lock_waits=on by reload, no restart pending" || fail "log_lock_waits not applied by reload"
echo "$AFTER" | grep -q 'track_io_timing=on source=configuration file pending_restart=false' && pass "track_io_timing=on by reload, no restart pending" || fail "track_io_timing not applied by reload"
PQ -c "select count(*) from pg_class" >/dev/null
IO="$(PQ -c "select 'reads='||sum(reads)||' read_ms='||coalesce(sum(read_time),0) from pg_stat_io where backend_type='client backend' and object='relation'")"
log "I/O time in pg_stat_io (client backends, relations): $IO"
if echo "$IO" | grep -Eq 'read_ms=0(\.0+)?$'; then fail "I/O time stays at 0"; else pass "I/O time is measured"; fi

log "B1. the same burst, with the two settings"
node "$CLIENT" "$PORT"; log "client exit=$?"
sleep 1
BURST | tail -16
V2=$(VALCOUNT)
log "occurrences of the bound value in the server log: before B1=$V1, after B1=$V2"
if [ "$V2" = "$V1" ]; then pass "settings on: the bound value is not written"; else fail "settings on: the bound value reached the log"; fi
L="$(BURST)"
echo "$L" | grep -q "still waiting for ShareLock on transaction" && pass "row lock wait named after 1 s" || fail "row lock wait not logged"
echo "$L" | grep -q "still waiting for AccessExclusiveLock on relation" && pass "table lock request named after 1 s" || fail "table lock request not logged"
echo "$L" | grep -q "still waiting for AccessShareLock on relation" && pass "the reader stuck behind it is named (pile-up signature)" || fail "pile-up signature not logged"
echo "$L" | grep -q 'DETAIL:  Process holding the lock' && pass "the holder and the queue are named" || fail "holder not named"
if echo "$L" | grep -q 'VALUE-MUST-NOT-APPEAR'; then fail "a value appears in a logged statement"; else pass "logged statements carry placeholders only"; fi

log "C. a SIGTERM sent from OUTSIDE to one server process"
docker exec -i "$C" psql -U postgres -d postgres -q -c "select pg_sleep(30)" >/dev/null 2>&1 &
VICTIM=$!
docker exec -i "$C" psql -U postgres -d postgres -q -c "select pg_sleep(8)" >/dev/null 2>&1 &
SURVIVOR=$!
sleep 2
BPID=$(PQ -c "select pid from pg_stat_activity where query='select pg_sleep(30)' and pid<>pg_backend_pid()")
log "victim backend pid: ${BPID:-none found}"
docker exec "$C" kill -TERM "$BPID"; log "kill exit=$?"
wait $SURVIVOR; SEXIT=$?
wait $VICTIM 2>/dev/null; VEXIT=$?
CLOG="$(docker logs "$C" 2>&1 | grep -E "terminated by signal|reinitializing|terminating any other|administrator" | tail -4 | cut -c1-230)"
echo "$CLOG"
if [ "$SEXIT" = "0" ]; then pass "the other session finished its query (exit 0): one signal, one session"; else fail "the other session ended with $SEXIT"; fi
if echo "$CLOG" | grep -q "reinitializing"; then fail "the server reinitialised: all sessions were dropped"; else pass "no reinitialisation, no crash recovery"; fi
log "victim session exit=$VEXIT (2 = psql lost its connection, expected)"
log "server still answers: $(PQ -c "select 'yes, t has '||count(*)||' rows' from t")"

log "A'. rollback: ALTER SYSTEM RESET x2 + reload"
PQ -c "ALTER SYSTEM RESET log_lock_waits" \
   -c "ALTER SYSTEM RESET track_io_timing" \
   -c "SELECT pg_reload_conf()"
sleep 2
BACK="$(SHOW)"; echo "$BACK"
log "postgresql.auto.conf after the rollback, without comments: [$(docker exec "$C" grep -v '^\s*#' "$AUTO" | sed '/^\s*$/d' | tr '\n' ' ')]"
echo "$BACK" | grep -q 'log_lock_waits=off source=default pending_restart=false' && echo "$BACK" | grep -q 'track_io_timing=off source=default pending_restart=false' && pass "rollback: both settings back to their defaults" || fail "rollback: a setting did not come back"

docker rm -f -v "$C" >/dev/null && log "throwaway removed, with its anonymous volume"
LEFT="$(docker ps -a --format '{{.Names}}' | grep -c "^$C\$")"
if [ "$LEFT" = "0" ]; then pass "no container named $C is left"; else fail "$LEFT container(s) named $C left"; fi
PROD_AFTER="$(PRODSTATE)"
log "production after:  ${PROD_AFTER:-not readable}"
if [ "$PROD_BEFORE" = "$PROD_AFTER" ]; then pass "production state unchanged"; else fail "production state changed during the rehearsal: read it before concluding anything"; fi

log "end: $FAILS failed check(s)"
exit "$FAILS"
