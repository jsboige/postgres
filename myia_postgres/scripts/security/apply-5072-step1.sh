#!/usr/bin/env bash
# roo-extensions#5072, option (c) approved by the user on 2026-12-06 ("OK pour la reco"), STEP 1:
# the account the 9 seats use stops being a superuser.
#
#   oid 10 (the initdb bootstrap superuser, named `unified_store`) is RENAMED `store_admin`
#   and its password is regenerated (printed once, never stored by this script).
#   A NEW role `unified_store` carries the SAME password as before, with LOGIN but
#   NOSUPERUSER/NOCREATEDB/NOCREATEROLE/NOREPLICATION/NOBYPASSRLS, and receives DML rights
#   (SELECT/INSERT/UPDATE/DELETE + sequence USAGE/SELECT) on schema public, plus matching
#   ALTER DEFAULT PRIVILEGES so future tables are covered.
#
# Why this shape (not table ownership): the approved end state is a dedicated nominative role
# per seat with least privileges; grants are that shape, ownership by a shared role would be
# a second migration later. Tables stay owned by the administration account.
#
# Effect on the seats: NONE. Same role name, same password, no connection string to change.
# Effect on in-flight sessions: none torn down by this script (measured: client sessions live
# under 3 minutes, so they recycle by themselves). Existing backends keep their old rights
# until they end - this script reports how many are left.
#
# Runs INSIDE the postgres container, fed on stdin:
#   docker exec -i <container> bash -s -- <mode>
# Modes:
#   check     read-only: preconditions + what apply would do. exit 0 ready / 1 not ready
#   apply     the change, in ONE transaction. exit 0 done / 3 failed (nothing applied) / 4 already applied
#   status    roles, grants, public relations, sessions still on the admin role
#   probe     as the fleet role over TCP: DML must work, every escalation is measured by PRIVILEGE
#             INTROSPECTION - no destructive statement is ever attempted (review of 2026-12-11)
#   rollback  inverse, in ONE transaction (rehearsed). exit 0 / 3
#
# Secrets: the fleet password is read from the container environment (POSTGRES_PASSWORD) and
# never printed. The new administration password is 32 bytes from the kernel generator
# (/dev/urandom - an md5(random()) derivation was rejected by the independent review of
# 2026-12-11), printed on ONE line as STORE_ADMIN_PASSWORD=<64 hex chars>, on apply only.
#
# Second independent review (2026-12-11), findings closed here:
#   3. both transactions set log_statement = none and log_min_duration_statement = -1 LOCALLY:
#      a statement that carries a password is never logged, whatever the server setting is;
#   4. rollback refuses an EMPTY fleet password (shell guard, before anything else):
#      "PASSWORD ''" would have cleared it and cut every seat;
#   5. the drop of the temporary superuser has its status tested, and probe P13 measures that
#      exactly one superuser is left;
#   7. the probe's advisory lock is taken with pg_try_advisory_xact_lock: it never waits;
#  10. the foreign-role check (C2) compares by equality, not by substring.
#  11. R0 (2026-12-11): the rollback is refused when step 2 is in place on the instance (a seat
#      role, the group store_fleet, or the #5072 (b) cap): it would not restore the state step 1
#      was applied to, and the way back has an order (the seats and the cap first).
set -uo pipefail

MODE="${1:-help}"
DB=unified_store
SOCK=/var/run/postgresql
ADMIN_ROLE=store_admin
FLEET_ROLE=unified_store
MOV="${PGMOV:-store_mover_tmp}"   # NOT a pg_ prefix: role names starting with pg_ are reserved since PG 16
POISON_FLOOR="${POISON_FLOOR:-15000}"
export FLEET_PW="${POSTGRES_PASSWORD:-}"
PASS=0; FAIL=0
IP=$(hostname -i 2>/dev/null | tr ' ' '\n' | grep -v '^127\.' | head -n 1); [ -n "${IP:-}" ] || IP=127.0.0.1

say()  { printf '%s\n' "$*"; }
ok()   { say "PASS | $1 | $2"; PASS=$((PASS+1)); }
bad()  { say "FAIL | $1 | $2"; FAIL=$((FAIL+1)); }
warn() { say "WARN | $1 | $2"; }
die()  { say "STOP | $*"; say "RESULT pass=$PASS fail=$FAIL"; exit 3; }

# reads/writes over the container's unix socket (pg_hba: "local all all trust")
q()  { psql -X -q -At -h "$SOCK" -U "$1" -d "$DB" "${@:2}" 2>&1; }
qs() { psql -X -q -At -v ON_ERROR_STOP=1 -h "$SOCK" -U "$1" -d "$DB" "${@:2}" 2>&1; }

drop_mover() { psql -X -q -At -h "$SOCK" -U "$(su_role)" -d "$DB" -c "DROP ROLE IF EXISTS $MOV" >/dev/null 2>&1; }

pick_user() {  # whichever of the two role names exists right now
  local u
  for u in "$FLEET_ROLE" "$ADMIN_ROLE"; do
    if [ "$(psql -X -q -At -h "$SOCK" -U "$u" -d "$DB" -c 'select 1' 2>/dev/null)" = "1" ]; then printf '%s' "$u"; return 0; fi
  done
  return 1
}
BOOT="$(pick_user)" || { say "STOP | aucun rôle connu ne peut se connecter (ni $FLEET_ROLE ni $ADMIN_ROLE)"; exit 3; }

# fresh | applied | unknown
state() {
  # raw booleans are compared one by one: under PG 18 text||boolean prints true/false, boolout prints t/f
  local n10 s10 fs
  n10="$(q "$BOOT" -c "select rolname from pg_roles where oid=10")"
  s10="$(q "$BOOT" -c "select rolsuper from pg_roles where oid=10")"
  fs="$(q "$BOOT" -c "select rolsuper from pg_roles where rolname='$FLEET_ROLE'")"
  if [ "$n10" = "$FLEET_ROLE" ] && [ "$s10" = "t" ]; then printf 'fresh'; return; fi
  if [ "$n10" = "$ADMIN_ROLE" ] && [ "$s10" = "t" ] && [ "$fs" = "f" ]; then printf 'applied'; return; fi
  printf 'unknown'
}
su_role() { [ "$(state)" = "applied" ] && printf '%s' "$ADMIN_ROLE" || printf '%s' "$FLEET_ROLE"; }  # the bootstrap superuser, under its current name

relcount() { q "$BOOT" -c "select count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='public' and c.relkind in ('r','p','v','m','f','S')"; }
relkinds() { q "$BOOT" -c "select relkind::text||'='||count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='public' and c.relkind in ('r','p','v','m','f','S') group by relkind order by relkind" | tr '\n' ' '; }
owners()   { q "$BOOT" -c "select pg_get_userbyid(c.relowner)||'='||count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='public' and c.relkind in ('r','p','v','m','f','S') group by c.relowner order by 1" | tr '\n' ' '; }

roles_line() {
  q "$BOOT" -c "select rolname||' super='||rolsuper||' createdb='||rolcreatedb||' createrole='||rolcreaterole||' login='||rolcanlogin||' repl='||rolreplication||' bypassrls='||rolbypassrls||' oid='||oid from pg_roles where rolname not like 'pg\_%' order by oid" | tr '\n' ';'
}

# TCP as the seats connect (pg_hba "host all all all scram-sha-256"): sslmode=prefer so the
# probe also works on a rehearsal container without TLS; the line reports whether TLS was used.
tcp() { PGPASSWORD="$FLEET_PW" psql -X -q -At "host=$IP port=5432 dbname=$DB user=$FLEET_ROLE sslmode=prefer connect_timeout=8" -c "$1" 2>&1; }
tcp_admin() { PGPASSWORD="${ADMIN_PW:-}" psql -X -q -At "host=$IP port=5432 dbname=$DB user=$ADMIN_ROLE sslmode=prefer connect_timeout=8" -c "$1" 2>&1; }
# The same, against a named address and with a named password: the probe has to be able to try a
# path and a DELIBERATELY WRONG password (P20, third independent review, 2026-12-12).
tcp_admin_at() { PGPASSWORD="$1" psql -X -q -At "host=$2 port=5432 dbname=$DB user=$ADMIN_ROLE sslmode=prefer connect_timeout=8" -c "$3" 2>&1; }
WHO="select 'user='||current_user||case when (select rolsuper from pg_roles where rolname=current_user) then ' SUPERUSER' else ' not-superuser' end||case when (select ssl from pg_stat_ssl where pid=pg_backend_pid()) then ' tls' else ' plain' end"
WHO_ADMIN="select 'user='||current_user||case when (select rolsuper from pg_roles where rolname=current_user) then ' SUPERUSER' else ' not-superuser' end"
# Is the #5072 (b) cap in force on this instance, and does it still name the shared role?
# The cap rule is "host unified_store <list> all scram-sha-256" (first match wins).
HBA_FILE="${PGDATA:-/var/lib/postgresql/data}/pg_hba.conf"
cap_list() { grep -E '^host[[:space:]]+unified_store[[:space:]]+[^[:space:]]+[[:space:]]+all[[:space:]]+scram-sha-256' "$HBA_FILE" 2>/dev/null | head -n 1 | awk '{print $3}'; }
on_access_list() { case ",${1:-}," in *",$2,"*) return 0;; esac; return 1; }
# The shared role leaves the access list in the last gesture of step 2. The probe then cannot
# reach it over TCP any more - and it must not report that as a fault: the rights of the shared
# role are still measured, over the local socket (which trusts).
FLEET_OFF_LIST=0
if [ -f "$HBA_FILE" ] && grep -q '#5072 (b) phase 1' "$HBA_FILE" 2>/dev/null; then
  cl="$(cap_list)"
  on_access_list "$cl" "$FLEET_ROLE" || FLEET_OFF_LIST=1
fi
# The path the probe measures the fleet role through.
probe_q() {
  if [ "$FLEET_OFF_LIST" = "1" ]; then q "$FLEET_ROLE" -c "$1"; else tcp "$1"; fi
}
PROBE_PATH_NAME="TCP"; [ "$FLEET_OFF_LIST" = "1" ] && PROBE_PATH_NAME="the local socket (the shared role is off the access list)"

status() {
  say "state=$(state) boot=$BOOT"
  say "roles: $(roles_line)"
  say "public_relations=$(relcount) kinds: $(relkinds) owners: $(owners)"
  say "schema public for $FLEET_ROLE: $(q "$BOOT" -c "select 'usage='||has_schema_privilege('$FLEET_ROLE','public','USAGE')||' create='||has_schema_privilege('$FLEET_ROLE','public','CREATE')")"
  say "grants: select=$(q "$BOOT" -c "select has_table_privilege('$FLEET_ROLE','public.conversations','SELECT')") insert=$(q "$BOOT" -c "select has_table_privilege('$FLEET_ROLE','public.messages','INSERT')") update=$(q "$BOOT" -c "select has_table_privilege('$FLEET_ROLE','public.messages','UPDATE')") delete=$(q "$BOOT" -c "select has_table_privilege('$FLEET_ROLE','public.messages','DELETE')") truncate=$(q "$BOOT" -c "select has_table_privilege('$FLEET_ROLE','public.messages','TRUNCATE')")"
  say "database: owner=$(q "$BOOT" -c "select pg_get_userbyid(datdba) from pg_database where datname=current_database()") temp_acl=$(q "$BOOT" -c "select coalesce(array_to_string(datacl,' '),'default') from pg_database where datname=current_database()")"
  say "sessions on $ADMIN_ROLE: $(q "$BOOT" -c "select count(*) from pg_stat_activity where usename='$ADMIN_ROLE' and backend_type='client backend' and pid<>pg_backend_pid()") | on $FLEET_ROLE: $(q "$BOOT" -c "select count(*) from pg_stat_activity where usename='$FLEET_ROLE' and backend_type='client backend' and pid<>pg_backend_pid()")"
  say "tcp fleet auth: $(tcp "$WHO")"
}

check_core() {  # shared by check and apply: every precondition, no side effect
  local st conv xact locks orphan out
  st="$(state)"
  if [ "$st" = "applied" ]; then
    ok "C0 state" "ALREADY_APPLIED (oid 10 = $ADMIN_ROLE superuser, $FLEET_ROLE exists and is not a superuser)"
    return 0
  fi
  [ "$st" = "fresh" ] && ok "C0 state" "fresh: oid 10 = $FLEET_ROLE superuser" || bad "C0 state" "unexpected: $st (roles: $(roles_line))"

  [ -n "$FLEET_PW" ] && ok "C1 fleet password present in container env" "POSTGRES_PASSWORD is set (value and length never printed)" || bad "C1 fleet password" "POSTGRES_PASSWORD empty"

  # Compared by EQUALITY (review, finding 10): a substring match let an orphan list holding
  # both the mover and a foreign role pass as a warning.
  orphan="$(q "$BOOT" -c "select string_agg(rolname,',') from pg_roles where rolname not like 'pg\_%' and rolname not in ('$FLEET_ROLE','$ADMIN_ROLE')")"
  case "$orphan" in
    "")     ok "C2 no foreign role" "only $FLEET_ROLE";;
    "$MOV") warn "C2 foreign role present" "a leftover $MOV is dropped by apply";;
    *)      bad "C2 no foreign role" "$orphan";;
  esac

  conv="$(q "$BOOT" -c "select count(*) from conversations")"
  if [ "${conv:-0}" -ge "$POISON_FLOOR" ] 2>/dev/null; then ok "C3 poison floor" "conversations=$conv >= $POISON_FLOOR"; else bad "C3 poison floor" "conversations=$conv < $POISON_FLOOR - refusing to touch the roles"; fi

  ok "C4 store relations" "public=$(relcount) kinds: $(relkinds) owners: $(owners)"

  xact="$(q "$BOOT" -c "select count(*) from pg_stat_activity where pid<>pg_backend_pid() and xact_start < now()-interval '30 seconds'")"
  locks="$(q "$BOOT" -c "select count(*) from pg_stat_activity where pid<>pg_backend_pid() and wait_event_type='Lock'")"
  if [ "${xact:-1}" = "0" ] && [ "${locks:-1}" = "0" ]; then ok "C5 no long transaction, no lock wait" "xact_gt30s=0 lock_waits=0"; else warn "C5 concurrency" "xact_gt30s=$xact lock_waits=$locks (apply uses lock_timeout 3s)"; fi

  say "INFO | C6 sessions: $(q "$BOOT" -c "select count(*)||' (oldest '||coalesce(max(round(extract(epoch from (now()-backend_start)))::int),0)||' s)' from pg_stat_activity where backend_type='client backend' and pid<>pg_backend_pid()")"
  out="$(tcp "$WHO")"
  case "$out" in
    *"user=$FLEET_ROLE"*) ok "C7 fleet password authenticates over TCP" "$out";;
    *) bad "C7 fleet password authenticates over TCP" "${out:0:120} - the seats would lose access; refusing";;
  esac
  if command -v od >/dev/null 2>&1 && [ -r /dev/urandom ]; then ok "C7b generator" "od + /dev/urandom present (32 random bytes for the administration password)"; else bad "C7b generator" "od or /dev/urandom missing: cannot generate a password"; fi
  # Informational (review, finding 3): the transaction sets both settings LOCALLY, so the
  # statement that carries a password is never logged, whatever the server-wide setting is.
  say "INFO | C7c server logging: $(q "$BOOT" -c "select 'log_statement='||current_setting('log_statement')||' log_min_duration_statement='||current_setting('log_min_duration_statement')") - both are set locally in the transaction"
  say "INFO | C8 apply would do: rename oid 10 -> $ADMIN_ROLE, new $FLEET_ROLE (same password, no superuser), GRANT DML on $(relcount) public relations, ALTER DEFAULT PRIVILEGES, regenerate the $ADMIN_ROLE password - all in ONE transaction"
}

do_apply() {
  local st rc adminpw
  st="$(state)"
  if [ "$st" = "applied" ]; then say "ALREADY_APPLIED"; exit 4; fi
  [ "$st" = "fresh" ] || die "unexpected role state: $st"
  check_core
  [ "$FAIL" -eq 0 ] || die "preconditions not met ($FAIL FAIL) - nothing changed"

  # 32 bytes from the kernel, 64 hex chars. Generated BEFORE anything is touched: a missing
  # generator stops the run with the roles unchanged.
  adminpw="$(od -An -tx1 -N32 /dev/urandom 2>/dev/null | tr -d ' \n')"
  case "$adminpw" in ""|*[!0-9a-f]*) die "the generator did not return 32 bytes of hex - nothing changed";; esac
  [ "${#adminpw}" -eq 64 ] || die "the generator returned ${#adminpw} chars instead of 64 - nothing changed"
  export ADMINPW="$adminpw"

  psql -X -q -At -v ON_ERROR_STOP=1 -h "$SOCK" -U "$(su_role)" -d "$DB" -c "DROP ROLE IF EXISTS $MOV" >/dev/null 2>&1
  qs "$(su_role)" -c "CREATE ROLE $MOV LOGIN SUPERUSER" >/dev/null || die "cannot create the temporary superuser"
  trap 'drop_mover' EXIT
  say "INFO | temporary superuser $MOV created (dropped at exit, including on failure)"

  # ONE transaction: renamed, recreated, granted, administration password set. Nothing can exist
  # half-applied; any error rolls everything back and the roles are unchanged.
  if psql -X -q -At -v ON_ERROR_STOP=1 -h "$SOCK" -U "$MOV" -d "$DB" <<SQL
\getenv fleet_pw FLEET_PW
\getenv adminpw ADMINPW
BEGIN;
SET LOCAL lock_timeout = '3s';
SET LOCAL statement_timeout = '180s';
-- the next statements carry passwords: this transaction must not log them, whatever the
-- server-wide setting is (review, finding 3)
SET LOCAL log_statement = 'none';
SET LOCAL log_min_duration_statement = -1;
ALTER ROLE $FLEET_ROLE RENAME TO $ADMIN_ROLE;
CREATE ROLE $FLEET_ROLE LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD :'fleet_pw';
GRANT USAGE ON SCHEMA public TO $FLEET_ROLE;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO $FLEET_ROLE;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO $FLEET_ROLE;
ALTER DEFAULT PRIVILEGES FOR ROLE $ADMIN_ROLE IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO $FLEET_ROLE;
ALTER DEFAULT PRIVILEGES FOR ROLE $ADMIN_ROLE IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO $FLEET_ROLE;
ALTER ROLE $ADMIN_ROLE PASSWORD :'adminpw';
COMMIT;
SQL
  then
    ok "A1 roles switched" "oid 10 = $ADMIN_ROLE (superuser), $FLEET_ROLE recreated without superuser and with the same password"
    ok "A2 administration password set in the same transaction" "64 hex chars from /dev/urandom, printed on one line below and never written by this script"
  else
    rc=$?
    die "the switch failed (rc=$rc) - the transaction was rolled back, roles unchanged (state=$(state))"
  fi

  printf 'STORE_ADMIN_PASSWORD=%s\n' "$ADMINPW"
  unset ADMINPW adminpw
  # The drop's STATUS is tested (review, finding 5): the previous call discarded it, announced
  # "dropped", and a leftover superuser could have gone unnoticed (probe P13 now measures it).
  if qs "$(su_role)" -c "DROP ROLE IF EXISTS $MOV" >/dev/null; then
    trap - EXIT
    say "INFO | temporary superuser $MOV dropped"
  else
    die "the temporary superuser $MOV could NOT be dropped - remove it by hand (DROP ROLE $MOV); state=$(state)"
  fi
  say "STATE=applied"
  status
  say "RESULT pass=$PASS fail=$FAIL"
  [ "$FAIL" -eq 0 ]
}

do_rollback() {
  local st i left seats
  # The equivalent of C1, missing here until the review (finding 4): with POSTGRES_PASSWORD
  # absent from the container environment, \getenv yields an EMPTY value and "PASSWORD ''"
  # CLEARS the fleet password - every seat would lose TCP access. Refused before anything.
  [ -n "$FLEET_PW" ] || die "POSTGRES_PASSWORD is empty in the container environment: the rollback would set an EMPTY fleet password and cut every seat - nothing changed"
  # R0 (2026-12-11): step 2 owns this instance now. Rolling step 1 back under it would leave the
  # seat roles - and the group store_fleet - with their rights, and the fleet role a superuser
  # again on the public surface. It is not the state step 1 was applied to: refused, and the
  # order of the way back is written down (docs/security-5072-roles-dedies.md).
  seats="$(q "$BOOT" -c "select string_agg(rolname,',') from pg_roles where rolname like 'seat.%' or rolname='store_fleet'")"
  case "$seats" in
    "") : ;;
    *) die "step 2 is in place on this instance ($seats): remove the seats and the cap first, then roll step 1 back - nothing changed";;
  esac
  if [ -f "$PGDATA/pg_hba.conf" ] && grep -q '#5072 (b) phase 1' "$PGDATA/pg_hba.conf"; then
    die "the #5072 (b) cap is installed on this instance: it keeps the fleet role on the public surface. Remove the cap first (apply-5072-step2-hba.sh --rollback-all) - nothing changed"
  fi
  st="$(state)"
  if [ "$st" = "fresh" ]; then say "NOTHING_TO_UNDO (already fresh)"; exit 0; fi
  [ "$st" = "applied" ] || die "unexpected role state: $st"

  local ADMIN_CONN="$ADMIN_ROLE"
  psql -X -q -At -h "$SOCK" -U "$ADMIN_CONN" -d "$DB" -c "select 1" >/dev/null 2>&1 || die "cannot connect as $ADMIN_ROLE"
  if [ "$(q "$ADMIN_CONN" -c "select rolsuper from pg_roles where rolname='$MOV'")" = "t" ]; then
    say "INFO | reusing the superuser $MOV left behind by the interrupted apply"
  else
    psql -X -q -At -h "$SOCK" -U "$ADMIN_CONN" -d "$DB" -c "DROP ROLE IF EXISTS $MOV" >/dev/null 2>&1
    qs "$ADMIN_CONN" -c "CREATE ROLE $MOV LOGIN SUPERUSER" >/dev/null || die "cannot create the temporary superuser"
  fi
  trap 'drop_mover' EXIT

  # stop the fleet sessions, targeted by construction: client backends of that one role
  left="$(q "$MOV" -c "select count(pg_terminate_backend(pid)) from pg_stat_activity where usename='$FLEET_ROLE' and backend_type='client backend' and pid<>pg_backend_pid()")"
  say "INFO | R1 sessions asked to end: ${left:-0}"
  for i in 1 2 3 4 5 6 7 8 9 10; do
    left="$(q "$MOV" -c "select count(*) from pg_stat_activity where usename='$FLEET_ROLE' and backend_type='client backend' and pid<>pg_backend_pid()")"
    [ "${left:-0}" = "0" ] && break
    sleep 1
  done
  say "INFO | R1b sessions still on $FLEET_ROLE: ${left:-0}"

  # ONE transaction: grants gone, fleet role dropped, oid 10 back to its old name and password.
  # Intermediate states are impossible; a failure leaves the applied state untouched.
  if psql -X -q -At -v ON_ERROR_STOP=1 -h "$SOCK" -U "$MOV" -d "$DB" <<SQL >/dev/null
\getenv fleet_pw FLEET_PW
BEGIN;
SET LOCAL lock_timeout = '3s';
SET LOCAL statement_timeout = '180s';
-- the last statement carries the fleet password: it must not be logged (review, finding 3)
SET LOCAL log_statement = 'none';
SET LOCAL log_min_duration_statement = -1;
REVOKE ALL ON SCHEMA public FROM $FLEET_ROLE;
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM $FLEET_ROLE;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM $FLEET_ROLE;
ALTER DEFAULT PRIVILEGES FOR ROLE $ADMIN_ROLE IN SCHEMA public REVOKE ALL ON TABLES FROM $FLEET_ROLE;
ALTER DEFAULT PRIVILEGES FOR ROLE $ADMIN_ROLE IN SCHEMA public REVOKE ALL ON SEQUENCES FROM $FLEET_ROLE;
DROP ROLE $FLEET_ROLE;
ALTER ROLE $ADMIN_ROLE RENAME TO $FLEET_ROLE;
-- The empty-password guard is the shell test at the top of do_rollback, and only that one:
-- psql does NOT interpolate a variable inside a dollar-quoted block (measured 2026-12-11: a DO
-- block written for the same purpose failed with a syntax error, on every value).
ALTER ROLE $FLEET_ROLE PASSWORD :'fleet_pw';
COMMIT;
SQL
  then ok "R2 rolled back in one transaction" "grants revoked, $FLEET_ROLE dropped, oid 10 back to $FLEET_ROLE with the fleet password"
  else die "R2 rollback transaction failed - nothing changed, state=$(state)"; fi

  if qs "$FLEET_ROLE" -c "DROP ROLE IF EXISTS $MOV" >/dev/null; then
    trap - EXIT
    say "INFO | temporary superuser $MOV dropped"
  else
    die "the temporary superuser $MOV could NOT be dropped - remove it by hand (DROP ROLE $MOV); state=$(state)"
  fi
  say "STATE=fresh"
  status
  say "RESULT pass=$PASS fail=$FAIL"
}

do_probe() {
  local out
  [ "$(state)" = "applied" ] || { say "STOP | probe requires the applied state"; exit 3; }
  if [ "$FLEET_OFF_LIST" = "1" ]; then
    say "NOTE | the shared role is OFF the access list of the #5072 (b) cap: it is refused over TCP by design, and the rights below are measured over the local socket"
  fi
  out="$(probe_q "$WHO")"
  case "$out" in
    *"user=$FLEET_ROLE not-superuser"*) ok "P1 fleet role over ${PROBE_PATH_NAME}" "$out";;
    *) bad "P1 fleet role over ${PROBE_PATH_NAME}" "$out";;
  esac
  out="$(probe_q "select count(*) from conversations")"
  case "$out" in (''|*ERROR*|*FATAL*) bad "P2 read conversations" "${out:0:120}";; (*) ok "P2 read conversations" "count=$out";; esac
  # The columns the insert names must exist: the shape of the store's table is part of what this
  # probe measures. A shape that differs is said as it is (which columns are missing), not as a
  # fault of the write path.
  p3_cols="$(probe_q "select coalesce(string_agg(attname,',' order by attnum),'-') from pg_attribute where attrelid='conversations'::regclass and attnum>0 and not attisdropped and attname in ('task_id','machine_id','harness','title','first_ts','last_ts','msg_count')")"
  case "$p3_cols" in
    (task_id,machine_id,harness,title,first_ts,last_ts,msg_count) ;;
    (*) bad "P3 insert (rolled back)" "the table conversations does not have the expected shape (found: $p3_cols)";;
  esac
  if [ "$p3_cols" = "task_id,machine_id,harness,title,first_ts,last_ts,msg_count" ]; then
    out="$(probe_q "begin; insert into conversations(task_id,machine_id,harness,title,first_ts,last_ts,msg_count) values ('probe-5072','probe','probe','probe',now(),now(),1); rollback; select 'dml-ok'")"
    case "$out" in (*dml-ok*) ok "P3 insert (rolled back)" "write path works";; (*) bad "P3 insert (rolled back)" "${out:0:120}";; esac
  fi
  out="$(probe_q "select 'sequences='||count(*)||' all_usage='||bool_and(has_sequence_privilege(current_user, c.oid, 'USAGE')) from pg_class c where c.relkind='S' and c.relnamespace='public'::regnamespace")"
  case "$out" in (*all_usage=true*) ok "P4 sequence USAGE" "$out (read-only check, no value consumed)";; (*) bad "P4 sequence USAGE" "${out:0:120}";; esac
  # Taken WITHOUT waiting (review, finding 7): the blocking form had no timeout, so a colliding
  # key held by a client session would hang the probe, and whatever cron runs it.
  out="$(probe_q "select pg_try_advisory_xact_lock(hashtext('probe-5072'))::text")"   # true | false
  case "$out" in
    (true) ok "P4b advisory lock" "the one non-DML statement of the client (pinned dashboard) works - taken without waiting";;
    (*ERROR*|*FATAL*) bad "P4b advisory lock" "${out:0:120}";;
    (*) bad "P4b advisory lock" "held by another session (${out:0:60}) - not a right problem; run the probe again when it is free";;
  esac

  # Privilege introspection instead of attempted escalations (independent review 2026-12-11:
  # the probe must not run destructive statements, and a refused statement is not the measure).
  out="$(probe_q "select 'attrs='||rolsuper||rolcreatedb||rolcreaterole||rolreplication||rolbypassrls from pg_roles where rolname=current_user")"
  case "$out" in ("attrs=falsefalsefalsefalsefalse") ok "P5 no role attribute" "super / createdb / createrole / replication / bypassrls all false";; (*) bad "P5 no role attribute" "${out:0:120}";; esac
  # P6 (third independent review, 2026-12-12, finding 5): under step 2 the shared role becomes a
  # member of the group role store_fleet - that is the expected shape, not a leak. Anything else
  # (another membership, or more than one) is measured as FAIL. Measured on the rehearsal
  # container: the fleet role sees its own memberships this way (memberships=1 names=store_fleet).
  out="$(probe_q "select 'memberships='||count(*)||' names='||coalesce(string_agg(distinct g.rolname,','),'-') from pg_auth_members m join pg_roles g on g.oid=m.roleid where m.member=(select oid from pg_roles where rolname=current_user)")"
  case "$out" in
    ("memberships=0 names=-"|"memberships=1 names=store_fleet") ok "P6 membership" "$out (a group of the seats under step 2 is the only membership allowed)";;
    (*) bad "P6 membership" "${out:0:120}";;
  esac
  out="$(probe_q "select 'serverroles='||count(*) from pg_auth_members m join pg_roles r on r.oid=m.roleid where m.member=(select oid from pg_roles where rolname=current_user) and r.rolname in ('pg_read_server_files','pg_write_server_files','pg_execute_server_program','pg_signal_backend')")"
  case "$out" in ("serverroles=0") ok "P7 no server-file or signal role" "pg_read_server_files / pg_write_server_files / pg_execute_server_program / pg_signal_backend: none";; (*) bad "P7 no server-file or signal role" "${out:0:120}";; esac
  out="$(probe_q "select 'alter_system='||has_parameter_privilege(current_user,'ssl','ALTER SYSTEM')")"
  case "$out" in ("alter_system=false") ok "P8 no ALTER SYSTEM" "has_parameter_privilege(ssl, ALTER SYSTEM)=false";; (*) bad "P8 no ALTER SYSTEM" "${out:0:120}";; esac
  # P9 (third independent review, 2026-12-12, finding 6): each of the four DML rights is tested
  # APART, on EVERY ordinary table of schema public. has_table_privilege with a comma-separated
  # list is true when ANY of the rights is held - measured on the rehearsal container on
  # 2026-12-12: a role holding SELECT alone passed 'SELECT,INSERT,UPDATE,DELETE'.
  out="$(probe_q "select 'tables='||count(*)||' dml_ok='||bool_and(has_table_privilege(current_user, c.oid, 'SELECT') and has_table_privilege(current_user, c.oid, 'INSERT') and has_table_privilege(current_user, c.oid, 'UPDATE') and has_table_privilege(current_user, c.oid, 'DELETE')) from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='public' and c.relkind='r'")"
  dml_line="$(probe_q "select 'authid='||has_table_privilege('pg_catalog.pg_authid','SELECT')||' truncate='||has_table_privilege('public.messages','TRUNCATE')")"
  case "$out" in
    (tables=0\ dml_ok=*) say "WARN | P9 table rights | no ordinary table in schema public: the DML check is vacuous here";;
    (*dml_ok=true*) case "$dml_line" in ("authid=false truncate=false") ok "P9 table rights" "$out (pg_authid unreadable, no TRUNCATE)";; (*) bad "P9 table rights" "$dml_line";; esac;;
    (*) bad "P9 table rights" "${out:0:120}";;
  esac
  out="$(probe_q "select 'schema_create='||has_schema_privilege('public','CREATE')||' db_create='||has_database_privilege(current_database(),'CREATE')||' owned='||(select count(*) from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='public' and c.relowner=(select oid from pg_roles where rolname=current_user))")"
  case "$out" in ("schema_create=false db_create=false owned=0") ok "P10 no create, owns nothing" "no CREATE on schema or database, 0 relations owned in public";; (*) bad "P10 no create, owns nothing" "${out:0:120}";; esac
  out="$(probe_q "select 'member_of_admin='||pg_has_role(current_user,'$ADMIN_ROLE','MEMBER')")"
  case "$out" in ("member_of_admin=false") ok "P11 cannot act as $ADMIN_ROLE" "pg_has_role(MEMBER)=false (SET SESSION AUTHORIZATION needs superuser or membership)";; (*) bad "P11 cannot act as $ADMIN_ROLE" "${out:0:120}";; esac
  out="$(probe_q "select 'admin_super='||rolsuper||' admin_createrole='||rolcreaterole from pg_roles where rolname='$ADMIN_ROLE'")"
  case "$out" in ("admin_super=true admin_createrole=true") ok "P12 administration account intact" "$ADMIN_ROLE keeps superuser and createrole";; (*) bad "P12 administration account intact" "${out:0:120}";; esac
  # Exactly ONE superuser (review, finding 5): a temporary superuser left behind by an interrupted
  # apply must be SEEN. The reference state of this store is $ADMIN_ROLE alone.
  out="$(probe_q "select 'superusers='||count(*)||' names='||coalesce(string_agg(rolname,','),'-') from pg_roles where rolsuper and rolname not like 'pg\_%'")"
  case "$out" in ("superusers=1 names=$ADMIN_ROLE") ok "P13 one superuser" "$ADMIN_ROLE is the only superuser: no temporary superuser was left behind";; (*) bad "P13 one superuser" "${out:0:120}";; esac

  if [ -n "${ADMIN_PW:-}" ]; then
    # P20 (third independent review, 2026-12-12, findings 5 and 6): the path is CHOSEN BY
    # MEASUREMENT. Under the #5072 (b) cap the administration rule is
    # "host unified_store store_admin 127.0.0.1/32 scram-sha-256": the own address is refused,
    # the loopback is the one that answers. A path on which ANY password is accepted proves
    # nothing (the image of a fresh container carries "host all all 127.0.0.1/32 trust"), so a
    # DELIBERATELY WRONG password must be refused first.
    p20_path=""; p20_note=""
    for p20_ip in "$IP" 127.0.0.1; do
      w="$(tcp_admin_at "definitely-not-the-password-000000000000" "$p20_ip" "$WHO_ADMIN")"
      case "$w" in
        *"password authentication failed"*) p20_path="$p20_ip"; p20_note="a wrong password is refused on $p20_ip"; break;;
        *"no pg_hba.conf entry"*|*"rejects connection"*) p20_note="$p20_ip refuses the role before the password (the access list)";;
        *) p20_note="$p20_ip answers without a password (trust): it cannot carry a proof";;
      esac
    done
    if [ -z "$p20_path" ]; then
      bad "P20 admin TCP auth with the new password" "no password-protected TCP path was found for $ADMIN_ROLE ($p20_note): the proof cannot be taken"
    else
      out="$(tcp_admin_at "$ADMIN_PW" "$p20_path" "$WHO_ADMIN")"
      case "$out" in
        *"user=$ADMIN_ROLE SUPERUSER"*) ok "P20 admin TCP auth with the new password" "$out ($p20_note)";;
        *) bad "P20 admin TCP auth with the new password" "${out:0:140} ($p20_note)";;
      esac
    fi
  else
    say "INFO | P20 skipped (ADMIN_PW not provided)"
  fi
  say "RESULT pass=$PASS fail=$FAIL"
  [ "$FAIL" -eq 0 ]
}

case "$MODE" in
  check)    st="$(state)"; check_core; say "RESULT pass=$PASS fail=$FAIL"; [ "$FAIL" -eq 0 ] || exit 1;;
  apply)    do_apply;;
  status)   status;;
  probe)    do_probe;;
  rollback) do_rollback;;
  *) say "usage: bash apply-5072-step1.sh check|apply|status|probe|rollback"; exit 2;;
esac