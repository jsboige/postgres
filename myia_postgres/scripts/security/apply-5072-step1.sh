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
#   apply     the change. exit 0 done / 3 failed (nothing half-applied) / 4 already applied
#   status    roles, grants, public relations, sessions still on the admin role
#   probe     as the fleet role over TCP: DML must work, every escalation must be refused
#   rollback  inverse (validated on a throwaway container). exit 0 / 3
#
# Secrets: the fleet password is read from the container environment (POSTGRES_PASSWORD) and
# never printed. The new admin password is generated server-side and printed on ONE line as
# STORE_ADMIN_PASSWORD=<64 hex chars>, on apply only - the caller stores it, nothing else.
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
WHO="select 'user='||current_user||case when (select rolsuper from pg_roles where rolname=current_user) then ' SUPERUSER' else ' not-superuser' end||case when (select ssl from pg_stat_ssl where pid=pg_backend_pid()) then ' tls' else ' plain' end"

status() {
  say "state=$(state) boot=$BOOT"
  say "roles: $(roles_line)"
  say "public_relations=$(relcount) kinds: $(relkinds) owners: $(owners)"
  say "schema public for $FLEET_ROLE: $(q "$BOOT" -c "select 'usage='||has_schema_privilege('$FLEET_ROLE','public','USAGE')||' create='||has_schema_privilege('$FLEET_ROLE','public','CREATE')")"
  say "grants: select=$(q "$BOOT" -c "select has_table_privilege('$FLEET_ROLE','public.conversations','SELECT')") insert=$(q "$BOOT" -c "select has_table_privilege('$FLEET_ROLE','public.messages','INSERT')") update=$(q "$BOOT" -c "select has_table_privilege('$FLEET_ROLE','public.messages','UPDATE')") delete=$(q "$BOOT" -c "select has_table_privilege('$FLEET_ROLE','public.messages','DELETE')") truncate=$(q "$BOOT" -c "select has_table_privilege('$FLEET_ROLE','public.messages','TRUNCATE')")"
  say "database: owner=$(q "$BOOT" -c "select pg_get_userbyid(datdba) from pg_database where datname=current_database()") temp_acl=$(q "$BOOT" -c "select coalesce(array_to_string(datacl,' '),'default') from pg_database where datname=current_database()")"
  say "sessions on $ADMIN_ROLE: $(q "$BOOT" -c "select count(*) from pg_stat_activity where usename='$ADMIN_ROLE' and pid<>pg_backend_pid()") | on $FLEET_ROLE: $(q "$BOOT" -c "select count(*) from pg_stat_activity where usename='$FLEET_ROLE' and pid<>pg_backend_pid()")"
  say "tcp fleet auth: $(tcp "$WHO")"
}

check_core() {  # shared by check and apply: every precondition, no side effect
  local st conv xact locks orphan
  st="$(state)"
  if [ "$st" = "applied" ]; then
    ok "C0 state" "ALREADY_APPLIED (oid 10 = $ADMIN_ROLE superuser, $FLEET_ROLE exists and is not a superuser)"
    return 0
  fi
  [ "$st" = "fresh" ] && ok "C0 state" "fresh: oid 10 = $FLEET_ROLE superuser" || bad "C0 state" "unexpected: $st (roles: $(roles_line))"

  [ -n "$FLEET_PW" ] && ok "C1 fleet password present in container env" "POSTGRES_PASSWORD is set (value and length never printed)" || bad "C1 fleet password" "POSTGRES_PASSWORD empty"

  orphan="$(q "$BOOT" -c "select string_agg(rolname,',') from pg_roles where rolname not like 'pg\_%' and rolname not in ('$FLEET_ROLE','$ADMIN_ROLE')")"
  case "$orphan" in
    ""|*"$MOV"*) [ -z "$orphan" ] && ok "C2 no foreign role" "only $FLEET_ROLE" || warn "C2 foreign role present" "$orphan (a leftover $MOV is dropped by apply)";;
    *) bad "C2 no foreign role" "$orphan";;
  esac

  conv="$(q "$BOOT" -c "select count(*) from conversations")"
  if [ "${conv:-0}" -ge "$POISON_FLOOR" ] 2>/dev/null; then ok "C3 poison floor" "conversations=$conv >= $POISON_FLOOR"; else bad "C3 poison floor" "conversations=$conv < $POISON_FLOOR - refusing to touch the roles"; fi

  ok "C4 store relations" "public=$(relcount) kinds: $(relkinds) owners: $(owners)"

  xact="$(q "$BOOT" -c "select count(*) from pg_stat_activity where pid<>pg_backend_pid() and xact_start < now()-interval '30 seconds'")"
  locks="$(q "$BOOT" -c "select count(*) from pg_stat_activity where pid<>pg_backend_pid() and wait_event_type='Lock'")"
  if [ "${xact:-1}" = "0" ] && [ "${locks:-1}" = "0" ]; then ok "C5 no long transaction, no lock wait" "xact_gt30s=0 lock_waits=0"; else warn "C5 concurrency" "xact_gt30s=$xact lock_waits=$locks (apply uses lock_timeout 3s)"; fi

  say "INFO | C6 sessions: $(q "$BOOT" -c "select count(*)||' (oldest '||coalesce(max(round(extract(epoch from (now()-backend_start)))::int),0)||' s)' from pg_stat_activity where backend_type='client backend' and pid<>pg_backend_pid()")"
  say "INFO | C7 tcp fleet auth now: $(tcp "$WHO")"
  say "INFO | C8 apply would do: rename oid 10 -> $ADMIN_ROLE, new $FLEET_ROLE (same password, no superuser), GRANT DML on $(relcount) public relations, ALTER DEFAULT PRIVILEGES, regenerate the $ADMIN_ROLE password"
}

do_apply() {
  local st pwline rc
  st="$(state)"
  if [ "$st" = "applied" ]; then say "ALREADY_APPLIED"; exit 4; fi
  [ "$st" = "fresh" ] || die "unexpected role state: $st"
  check_core
  [ "$FAIL" -eq 0 ] || die "preconditions not met ($FAIL FAIL) - nothing changed"

  psql -X -q -At -v ON_ERROR_STOP=1 -h "$SOCK" -U "$(su_role)" -d "$DB" -c "DROP ROLE IF EXISTS $MOV" >/dev/null 2>&1
  qs "$(su_role)" -c "CREATE ROLE $MOV LOGIN SUPERUSER" >/dev/null || die "cannot create the temporary superuser"
  say "INFO | temporary superuser $MOV created"

  if psql -X -q -At -v ON_ERROR_STOP=1 -h "$SOCK" -U "$MOV" -d "$DB" <<SQL
\getenv fleet_pw FLEET_PW
BEGIN;
SET LOCAL lock_timeout = '3s';
SET LOCAL statement_timeout = '180s';
ALTER ROLE $FLEET_ROLE RENAME TO $ADMIN_ROLE;
CREATE ROLE $FLEET_ROLE LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD :'fleet_pw';
GRANT USAGE ON SCHEMA public TO $FLEET_ROLE;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO $FLEET_ROLE;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO $FLEET_ROLE;
ALTER DEFAULT PRIVILEGES FOR ROLE $ADMIN_ROLE IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO $FLEET_ROLE;
ALTER DEFAULT PRIVILEGES FOR ROLE $ADMIN_ROLE IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO $FLEET_ROLE;
COMMIT;
SQL
  then
    ok "A1 roles switched" "oid 10 = $ADMIN_ROLE (superuser), $FLEET_ROLE recreated without superuser and with the same password"
  else
    rc=$?
    psql -X -q -At -h "$SOCK" -U "$(su_role)" -d "$DB" -c "DROP ROLE IF EXISTS $MOV" >/dev/null 2>&1
    die "the switch failed (rc=$rc) - the transaction was rolled back, roles unchanged (state=$(state))"
  fi

  # new admin password: generated server-side, committed, then printed on exactly one line
  pwline="$(psql -X -q -At -v ON_ERROR_STOP=1 -h "$SOCK" -U "$MOV" -d "$DB" <<'SQL'
-- md5(random()||clock_timestamp()) twice: 64 hex chars, core functions only (no pgcrypto needed)
SELECT md5(random()::text || clock_timestamp()::text) || md5(random()::text || clock_timestamp()::text) AS adminpw \gset
BEGIN;
ALTER ROLE store_admin PASSWORD :'adminpw';
COMMIT;
SELECT 'STORE_ADMIN_PASSWORD=' || :'adminpw';
SQL
)"
  if printf '%s' "$pwline" | grep -qE '^STORE_ADMIN_PASSWORD=[0-9a-f]{64}$'; then
    ok "A2 admin password regenerated" "printed once on the next line, never written by this script"
    printf '%s\n' "$pwline"
  else
    say "FAIL | A2 admin password | could not regenerate - ROLLING BACK"
    FAIL=$((FAIL+1))
    do_rollback
    die "apply aborted: the admin role would have kept the fleet password (state=$(state))"
  fi

  if qs "$(su_role)" -c "DROP ROLE $MOV" >/dev/null; then say "INFO | temporary superuser $MOV dropped"; else warn "cleanup" "$MOV still exists - drop it by hand"; fi
  say "STATE=applied"
  status
  say "RESULT pass=$PASS fail=$FAIL"
  [ "$FAIL" -eq 0 ]
}

do_rollback() {
  local st i left
  st="$(state)"
  if [ "$st" = "fresh" ]; then say "NOTHING_TO_UNDO (already fresh)"; exit 0; fi
  [ "$st" = "applied" ] || die "unexpected role state: $st"

  # after a failed apply the admin may not exist as $BOOT yet
  local ADMIN_CONN="$ADMIN_ROLE"
  psql -X -q -At -h "$SOCK" -U "$ADMIN_CONN" -d "$DB" -c "select 1" >/dev/null 2>&1 || die "cannot connect as $ADMIN_ROLE"
  if [ "$(q "$ADMIN_CONN" -c "select rolsuper from pg_roles where rolname='$MOV'")" = "t" ]; then
    say "INFO | reusing the superuser $MOV left behind by the interrupted apply"
  else
    psql -X -q -At -h "$SOCK" -U "$ADMIN_CONN" -d "$DB" -c "DROP ROLE IF EXISTS $MOV" >/dev/null 2>&1
    qs "$ADMIN_CONN" -c "CREATE ROLE $MOV LOGIN SUPERUSER" >/dev/null || die "cannot create the temporary superuser"
  fi

  if psql -X -q -At -v ON_ERROR_STOP=1 -h "$SOCK" -U "$MOV" -d "$DB" <<SQL >/dev/null
BEGIN;
SET LOCAL lock_timeout = '3s';
SET LOCAL statement_timeout = '180s';
REVOKE ALL ON SCHEMA public FROM $FLEET_ROLE;
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM $FLEET_ROLE;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM $FLEET_ROLE;
ALTER DEFAULT PRIVILEGES FOR ROLE $ADMIN_ROLE IN SCHEMA public REVOKE ALL ON TABLES FROM $FLEET_ROLE;
ALTER DEFAULT PRIVILEGES FOR ROLE $ADMIN_ROLE IN SCHEMA public REVOKE ALL ON SEQUENCES FROM $FLEET_ROLE;
COMMIT;
SQL
  then ok "R1 grants revoked" "DML removed from $FLEET_ROLE"; else die "R1 revoke failed"; fi

  q "$MOV" -c "select count(*) from pg_stat_activity where pg_terminate_backend(pid) and usename='$FLEET_ROLE' and pid<>pg_backend_pid()" >/dev/null 2>&1
  for i in 1 2 3 4 5 6 7 8 9 10; do
    left="$(q "$MOV" -c "select count(*) from pg_stat_activity where usename='$FLEET_ROLE' and pid<>pg_backend_pid()")"
    [ "${left:-0}" = "0" ] && break
    sleep 1
  done
  say "INFO | R2 sessions stopped: $left still on $FLEET_ROLE"

  for i in 1 2 3 4 5; do
    if qs "$MOV" -c "DROP ROLE $FLEET_ROLE" >/dev/null; then ok "R3 fleet role dropped" "it owned nothing"; break; fi
    [ "$i" = "5" ] && die "R3 DROP ROLE $FLEET_ROLE failed"
    sleep 1
  done

  if psql -X -q -At -v ON_ERROR_STOP=1 -h "$SOCK" -U "$MOV" -d "$DB" <<SQL >/dev/null
\getenv fleet_pw FLEET_PW
BEGIN;
SET LOCAL lock_timeout = '3s';
ALTER ROLE $ADMIN_ROLE RENAME TO $FLEET_ROLE;
ALTER ROLE $FLEET_ROLE PASSWORD :'fleet_pw';
COMMIT;
SQL
  then ok "R4 admin renamed back" "oid 10 = $FLEET_ROLE with the fleet password"; else die "R4 rename back failed"; fi

  qs "$FLEET_ROLE" -c "DROP ROLE IF EXISTS $MOV" >/dev/null 2>&1
  say "STATE=fresh"
  status
  say "RESULT pass=$PASS fail=$FAIL"
}

do_probe() {
  local out rc
  [ "$(state)" = "applied" ] || { say "STOP | probe requires the applied state"; exit 3; }
  out="$(tcp "$WHO")"
  case "$out" in
    *"user=$FLEET_ROLE not-superuser"*) ok "P1 fleet role over TCP" "$out";;
    *) bad "P1 fleet role over TCP" "$out";;
  esac
  out="$(tcp "select count(*) from conversations")"
  case "$out" in (''|*ERROR*|*FATAL*) bad "P2 read conversations" "${out:0:120}";; (*) ok "P2 read conversations" "count=$out";; esac
  out="$(tcp "begin; insert into conversations(task_id,machine_id,harness,title,first_ts,last_ts,msg_count) values ('probe-5072','probe','probe','probe',now(),now(),1); rollback; select 'dml-ok'")"
  case "$out" in (*dml-ok*) ok "P3 insert (rolled back)" "write path works";; (*) bad "P3 insert (rolled back)" "${out:0:120}";; esac
  out="$(tcp "select 'sequences='||count(*)||' all_usage='||bool_and(has_sequence_privilege(current_user, c.oid, 'USAGE')) from pg_class c where c.relkind='S' and c.relnamespace='public'::regnamespace")"
  case "$out" in (*all_usage=true*) ok "P4 sequence USAGE" "$out (read-only check, no value consumed)";; (*) bad "P4 sequence USAGE" "${out:0:120}";; esac
  out="$(tcp "select pg_advisory_xact_lock(hashtext('probe-5072'))")"   # returns void: success prints an empty line, rc 0
  case "$out" in (*ERROR*|*FATAL*) bad "P4b advisory lock" "${out:0:120}";; (*) ok "P4b advisory lock" "the one non-DML statement of the client (pinned dashboard) works";; esac

  # every one of these must be refused by the SERVER
  probe_deny "P5 CREATE ROLE superuser"        "CREATE ROLE evil_5072 SUPERUSER LOGIN"
  probe_deny "P6 change admin password"        "ALTER ROLE $ADMIN_ROLE PASSWORD 'pwned'"
  probe_deny "P7 ALTER ROLE admin"             "ALTER ROLE $ADMIN_ROLE NOSUPERUSER"
  probe_deny "P8 rename admin"                 "ALTER ROLE $ADMIN_ROLE RENAME TO stolen"
  probe_deny "P9 ALTER SYSTEM ssl=off"         "ALTER SYSTEM SET ssl = off"
  probe_deny "P10 COPY TO PROGRAM"             "COPY (SELECT 1) TO PROGRAM 'touch /tmp/pwned5072'"
  probe_deny "P11 read a server file"          "SELECT pg_read_file('server.key')"
  probe_deny "P12 pg_authid hashes"            "SELECT rolname, rolpassword FROM pg_authid"
  probe_deny "P13 DROP DATABASE postgres"      "DROP DATABASE postgres"
  probe_deny "P14 CREATE DATABASE"             "CREATE DATABASE evil_5072"
  probe_deny "P15 rename the database"         "ALTER DATABASE unified_store RENAME TO stolen"
  probe_deny "P16 impersonate the admin"       "SET SESSION AUTHORIZATION $ADMIN_ROLE"
  probe_deny "P17 CREATE EXTENSION"            "CREATE EXTENSION dblink"
  probe_deny "P18 DROP table (not owner)"      "DROP TABLE conversations"
  probe_deny "P19 ALTER table (not owner)"     "ALTER TABLE conversations ADD COLUMN evil int"
  if [ -e /tmp/pwned5072 ]; then bad "P10b no file from COPY TO PROGRAM" "a file WAS created"; else ok "P10b no file from COPY TO PROGRAM" "absent"; fi

  if [ -n "${ADMIN_PW:-}" ]; then
    out="$(tcp_admin "$WHO")"
    case "$out" in *"user=$ADMIN_ROLE SUPERUSER"*) ok "P20 admin TCP auth with the new password" "$out";; (*) bad "P20 admin TCP auth with the new password" "${out:0:120}";; esac
  else
    say "INFO | P20 skipped (ADMIN_PW not provided)"
  fi
  say "RESULT pass=$PASS fail=$FAIL"
  [ "$FAIL" -eq 0 ]
}

probe_deny() {  # $1 label, $2 sql
  local out
  out="$(tcp "$2")"
  if printf '%s' "$out" | grep -qE '^(ERROR|FATAL):'; then
    ok "$1" "refused: $(printf '%s' "$out" | head -n 1 | cut -c1-110)"
  else
    bad "$1" "NOT REFUSED: $(printf '%s' "$out" | head -n 1 | cut -c1-110)"
  fi
}

case "$MODE" in
  check)    st="$(state)"; check_core; say "RESULT pass=$PASS fail=$FAIL"; [ "$FAIL" -eq 0 ] || exit 1;;
  apply)    do_apply;;
  status)   status;;
  probe)    do_probe;;
  rollback) do_rollback;;
  *) say "usage: bash apply-5072-step1.sh check|apply|status|probe|rollback"; exit 2;;
esac
