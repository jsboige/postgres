#!/usr/bin/env bash
# #5072 option (c), step 2 - reissues (rotates) the password of ONE seat role, and proves it.
#
#   bash myia_postgres/scripts/security/rotate-seat-role-password.sh --seat <machine>.<workspace> --store-in PATH
#        [--check] [--container NAME] [--db NAME] [--allow-production]
#
#   --check             read-only: exit 0 when the run would act, exit 1 when it would be
#                       refused (the lines say why; on production the missing
#                       --allow-production is a NOTE here, not a refusal). When --store-in is a
#                       file that holds THIS role, its stored value is proven over TCP.
#   --store-in PATH     where the new password is handed over: a NEW file, or the file that
#                       already holds the credentials of this same role
#   --container NAME    default: postgres_production
#   --db NAME           default: unified_store
#   --allow-production  REQUIRED to rotate on postgres_production
#
# WHY a rotation and not "remove, then create": dropping a role ends its open sessions;
# ALTER ROLE ... PASSWORD changes the credential of the NEXT connections only. A client that
# reconnects with the previous value is refused until it reloads its credentials.
#
# THIS SCRIPT WRITES. Two interlocks:
#   --check              read-only: says what WOULD happen. Changes nothing, writes nothing.
#   --allow-production   REQUIRED on postgres_production. Without it the run is REFUSED before
#                        the first statement.
#
# Where the password goes - never to a dashboard, an issue, a message, a log, nor to the
# standard output (measured 2026-12-11: the commands of an agent session are rows of the
# conversation store within minutes). The same content as create-seat-role.sh: PGUSER and
# PGPASSWORD. It is written FIRST to PATH.pending, BEFORE the password is in force,
# and renamed over PATH at the end: a run that dies in between leaves the credentials on the
# disk, not nowhere.
#
# The file is created under umask 077 and chmod 600 is asked for - then its mode is READ BACK
# and printed, never assumed. Measured 2026-12-27 on ai-01: Git Bash mounts NTFS with noacl,
# so chmod changes nothing there (mode 644 whatever the request) and what protects the file is
# the NTFS permissions it inherits from its directory - the script then says so in a NOTE.
#
# The proof path is CHOSEN BY MEASUREMENT, never assumed: a deliberately wrong password must
# come back refused with "password authentication failed". A path that accepts any password
# (trust) proves nothing and is not used.
#
# exit 0 = rotated: the new password is in force, proven over TCP, handed over, and - when the
#          lane held a previous value - that value is proven refused (or --check: would act)
#      1 = --check only: the run would be REFUSED (the lines say why)
#      2 = usage
#      3 = refused, or the change FAILED and is proven NOT in force (the pending file is removed)
#      4 = the password IS set, or MAY be, and was not handed over: NOT proven over TCP, or the
#          call failed while the server applied it. The pending file holds it; read it by hand,
#          then rename or remove it before a rerun (never overwritten)
#      5 = set and proven, but a rights proof failed or it was not handed over: the pending
#          file holds it - a human must look (read it, then remove it by hand)
#      6 = handed over, but the previous value is still accepted over TCP
#    130 = interrupted: the lines say whether the new password is in force and where it sits
set -uo pipefail
export MSYS_NO_PATHCONV=1      # Git Bash would rewrite container paths into Windows paths

abs_dir() { if command -v cygpath >/dev/null 2>&1; then cygpath -am "$1"; else (cd "$1" && pwd); fi; }
HERE="$(abs_dir "$(dirname "$0")")"
APP_ROOT="$(dirname "$(dirname "$HERE")")"
REPO_ROOT="$(dirname "$APP_ROOT")"
[ -f "$REPO_ROOT/myia_postgres/scripts/security/rotate-seat-role-password.sh" ] || { echo "REFUSED | the repository root was not resolved from this script's location (got '$REPO_ROOT')"; exit 3; }
case "$REPO_ROOT" in [A-Za-z]:/*|/*) ;; *) echo "REFUSED | the repository root is not an absolute path (got '$REPO_ROOT')"; exit 3;; esac

SEAT=""
STORE_IN=""
CONTAINER="postgres_production"
DB="unified_store"
CHECK=0
ALLOW_PROD=0
usage() { echo "usage: $0 --seat <machine>.<workspace> --store-in PATH [--check] [--container NAME] [--db NAME] [--allow-production]"; }
while [ $# -gt 0 ]; do
  case "$1" in
    --seat)             SEAT="${2:-}"; shift;;
    --store-in)         STORE_IN="${2:-}"; shift;;
    --container)        CONTAINER="${2:-}"; shift;;
    --db)               DB="${2:-}"; shift;;
    --check)            CHECK=1;;
    --allow-production) ALLOW_PROD=1;;
    --print-password)   echo "REFUSED | there is no --print-password: the output of a session is stored and read far beyond it. Say --store-in PATH (nothing was changed)"; exit 3;;
    *) usage; exit 2;;
  esac
  shift
done
[ -n "$SEAT" ] || { echo "REFUSED | --seat is mandatory"; usage; exit 2; }
case "$SEAT" in
  seat.*) echo "REFUSED | --seat wants <machine>.<workspace>: the script adds the prefix seat. itself (got '$SEAT')"; exit 2;;
  *[!a-zA-Z0-9._-]*) echo "REFUSED | the seat name may only hold letters, digits, dot, dash and underscore"; exit 2;;
  pg_*) echo "REFUSED | the prefix pg_ is reserved by PostgreSQL"; exit 2;;
esac
[ "${#SEAT}" -le 59 ] || { echo "REFUSED | the role name would be 'seat.$SEAT' (${#SEAT} bytes + 5): PostgreSQL keeps 63"; exit 2; }
ROLE="seat.$SEAT"
# The role name holds dots and dashes: in SQL it is a quoted identifier. The charset checked
# above forbids the double quote, so the quoting is safe.
ROLE_SQL="\"$ROLE\""

sock_q() { docker exec "$CONTAINER" psql -X -q -At -v ON_ERROR_STOP=1 -h /var/run/postgresql -U store_admin -d postgres -c "$1" 2>&1; }
db_q()   { docker exec "$CONTAINER" psql -X -q -At -v ON_ERROR_STOP=1 -h /var/run/postgresql -U store_admin -d "$DB" -c "$1" 2>&1; }
sessions_of_role() { sock_q "select count(*) from pg_stat_activity where usename='$ROLE' and backend_type='client backend' and pid<>pg_backend_pid()" | tr -d '\r'; }

# ---- interlocks: decided BEFORE the first statement --------------------------------------------
# A --check evaluates them too, and its exit code says the same thing as its lines.
WOULD_REFUSE=0
refuse() {   # in a --check: said and remembered (exit 1 at the end). Otherwise: exit 3.
  if [ "$CHECK" = "1" ]; then echo "WOULD BE REFUSED | $1"; WOULD_REFUSE=1; return 1; fi
  echo "REFUSED | $1"; exit 3
}
# Interlock 1. Production is the DEFAULT container. A run that changes a password there must say so.
if [ "$CHECK" != "1" ] && [ "$CONTAINER" = "postgres_production" ] && [ "$ALLOW_PROD" != "1" ]; then
  echo "REFUSED | this run would ROTATE a seat password on $CONTAINER. Add --allow-production to confirm, or --check to look without changing anything."
  echo "REFUSED | nothing was changed."
  exit 3
fi
# Interlock 2. The password must have somewhere to go, decided BEFORE it exists.
[ -n "$STORE_IN" ] || refuse "say where the password goes: --store-in PATH (nothing was changed)"

# Interlock 3. --store-in: never the file docker compose reads, never committable, never the
# credentials of ANOTHER role. An existing file is accepted only when it names THIS role: the
# lane's own copy, whose value will be proven refused after the rotation.
IGNORED=""
OLD=""
if [ -n "$STORE_IN" ]; then
  sdir="$(abs_dir "$(dirname "$STORE_IN")")"; sfile="$(basename "$STORE_IN")"
  STORE_IN="$sdir/$sfile"
  if [ "$STORE_IN" = "$APP_ROOT/.env" ]; then
    refuse "$APP_ROOT/.env is read by docker compose: every key of it enters the database container's environment (nothing was changed)"
  elif [ -e "$STORE_IN.pending" ]; then
    refuse "$STORE_IN.pending exists: a previous run stopped before handing the file over - read that file by hand and remove it, then rerun. This script never overwrites a file (nothing was changed)"
  elif [ ! -d "$sdir" ]; then
    refuse "the directory $sdir does not exist (nothing was changed)"
  elif git -C "$sdir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    if git -C "$sdir" check-ignore -q -- "$STORE_IN" 2>/dev/null; then IGNORED="ignored by git"
    else refuse "$STORE_IN would be inside a git repository without being ignored (nothing was changed)"; fi
    # The pending twin holds the same password under another name: an ignore rule that names the
    # file does not always name its .pending twin.
    git -C "$sdir" check-ignore -q -- "$STORE_IN.pending" 2>/dev/null \
      || refuse "$STORE_IN.pending would be inside a git repository without being ignored: it holds the password (nothing was changed)"
  else
    IGNORED="outside any git repository"
  fi
fi
if [ -n "$STORE_IN" ] && [ -e "$STORE_IN" ]; then
  if [ "$(tr -d '\r' < "$STORE_IN" | grep -c -x -F "PGUSER=$ROLE")" = "1" ]; then
    OLD="$(tr -d '\r' < "$STORE_IN" | grep -E '^PGPASSWORD=[0-9a-f]{64}$' | head -n 1 | cut -d= -f2-)"
    [ -n "$OLD" ] || refuse "$STORE_IN names $ROLE but holds no PGPASSWORD line (64 hex chars): this script never overwrites a file it cannot read back (nothing was changed)"
  else
    refuse "$STORE_IN exists and is not the credentials of $ROLE: this script never overwrites another file (nothing was changed)"
  fi
fi
[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" = "true" ] || { echo "REFUSED | container $CONTAINER is not running"; exit 3; }

# ---- preconditions (read-only) ----------------------------------------------------------------
adm="$(sock_q "select 'role='||rolname||' super='||rolsuper||' login='||rolcanlogin from pg_roles where rolname='store_admin'")"
case "$adm" in
  "role=store_admin super=true login=true") ;;
  *) echo "REFUSED | the administration role must be a login superuser (got: $adm)"; exit 3;;
esac
[ "$(sock_q "select count(*) from pg_database where datname='$DB'")" = "1" ] || { echo "REFUSED | the database $DB is absent"; exit 3; }
ATTR_SQL="select coalesce((select 'role='||rolname||' super='||rolsuper||' createdb='||rolcreatedb||' createrole='||rolcreaterole||' replication='||rolreplication||' bypassrls='||rolbypassrls||' login='||rolcanlogin from pg_roles where rolname='$ROLE'),'absent')"
shape="$(sock_q "$ATTR_SQL")"
case "$shape" in
  "role=$ROLE super=false createdb=false createrole=false replication=false bypassrls=false login=true") ;;
  absent) refuse "$ROLE does not exist on $CONTAINER: create it with create-seat-role.sh first (nothing was changed)"; shape="absent";;
  *) refuse "unexpected attributes for $ROLE: $shape (nothing was changed)";;
esac
# The statement carries a password: the server must not log it, whatever its setting. The
# same two SETs open the session that sends it. A statement that FAILS is logged with its
# text - but a password of a statement that failed is in force nowhere.
settings="$(sock_q "select 'log_statement='||current_setting('log_statement')||' min_duration='||current_setting('log_min_duration_statement')||' encryption='||current_setting('password_encryption')")"
case "$settings" in
  "log_statement=none min_duration=-1 encryption=scram-sha-256") ;;
  *) refuse "the server must not log the statement that carries a password: log_statement none, log_min_duration_statement -1, password_encryption scram-sha-256 (got: $settings; nothing was changed)";;
esac
member="$(sock_q "select count(*) from pg_auth_members am join pg_roles g on g.oid=am.roleid join pg_roles m on m.oid=am.member where g.rolname='store_fleet' and m.rolname='$ROLE'")"

# Runs INSIDE the container as ONE argument of bash -c (so it holds no single quote): $1 = role,
# $2 = database, $3 = path (own-ip or loopback). Reads the password on the first line of stdin,
# the statement to run on the next line. TCP on the chosen address (scram-sha-256).
# Measured 2026-12-27 on a throwaway with TLS on: with sslmode=prefer a REFUSED password opens
# TWO server connections - over TLS, then once more in clear (the fallback of "prefer", shown
# with a pg_hba that rejects non-TLS connections: "no encryption") - so two FATAL lines per
# refused attempt; require and disable open one. A valid password opens one, over TLS. The
# own-ip path stays inside the container's network namespace, so the fallback leaves no wire.
TCP_HELPER='IFS= read -r PGPASSWORD; export PGPASSWORD; case "$3" in loopback) IP=127.0.0.1;; *) IP=$(hostname -i 2>/dev/null | tr " " "\n" | grep -v "^127\." | head -n 1); [ -n "$IP" ] || IP=127.0.0.1;; esac; exec psql -X -q -At -v ON_ERROR_STOP=1 "host=$IP port=5432 dbname=$2 user=$1 sslmode=prefer connect_timeout=8" -f -'
AUTH_SQL="select 'AUTH-OK '||current_user||case when (select ssl from pg_stat_ssl where pid=pg_backend_pid()) then ' tls' else ' plain' end;"

# Every call that waits on the server is cut after a bound: a signal is served only once the
# foreground call returns (measured 2026-12-27: a TERM sent during a hung proof was served
# 121 s later, after the three attempts). 124 is the code of a call that was cut.
EXEC_TIMEOUT=60     # the call that carries the change
AUTH_TIMEOUT=30     # one proof attempt

# tcp_auth ROLE PASSWORD PATH [SQL] : prints without a secret; with no SQL, prints the AUTH-OK line.
# returns 0 = the session opened (the statement ran), 1 = the server refused the credentials,
#          2 = no verdict (never a refusal), 3 = the session opened and the statement failed.
# A no-verdict is retried: measured 2026-12-11, some exec sessions answered "no password
# supplied" for a valid value.
tcp_auth() {
  local out rc try sql="${4:-$AUTH_SQL}"
  for try in 1 2 3; do
    out="$( { printf '%s\n' "$2"; printf '%s\n' "$sql"; } | timeout "$AUTH_TIMEOUT" docker exec -i "$CONTAINER" bash -c "$TCP_HELPER" -- "$1" "$DB" "$3" 2>&1)"; rc=$?
    out="${out//$'\r'/}"
    case "$out" in
      *"password authentication failed"*) echo "AUTH-REFUSED ($1 over TCP, $3)"; return 1;;
    esac
    if [ "$rc" -eq 0 ] && [ -n "$out" ]; then printf '%s\n' "$out"; return 0; fi
    # A statement that failed is a verdict of another kind: the session opened, the server
    # refused the statement (a right that is missing). It is not retried.
    if [ "$rc" -eq 3 ] && printf '%s' "$out" | grep -q 'ERROR:'; then break; fi
    [ "$try" -eq 3 ] || sleep 1
  done
  red="$(printf '%s' "$out" | sed "s/$2/<redacted>/g")"
  say="$(printf '%s\n' "$red" | grep -m1 -E 'ERROR:|FATAL:')"; [ -n "$say" ] || say="$(printf '%s\n' "$red" | head -n 1)"
  say="$(printf '%s' "$say" | cut -c1-160)"
  if [ "$rc" -eq 3 ] && printf '%s' "$out" | grep -q 'ERROR:'; then echo "STMT-ERROR ($1 over TCP, $3): $say"; return 3; fi
  echo "AUTH-ERROR ($1 over TCP, $3) rc=$rc after 3 attempts: $say$( [ "$rc" = 124 ] && printf ' [124 = the last attempt was cut at %s s]' "$AUTH_TIMEOUT" )"
  return 2
}
PROBE_PATH=""
select_probe_path() {
  local p
  for p in own-ip loopback; do
    tcp_auth "$ROLE" "definitely-not-the-password-000000000000" "$p" >/dev/null 2>&1
    case "$?" in
      1) PROBE_PATH="$p"; echo "PATH | $p is password-protected for $ROLE (a wrong password is refused)"; return 0;;
      0) echo "PATH | $p accepts ANY password (trust): it cannot carry a proof";;
      *) echo "PATH | $p gave no verdict for a wrong password";;
    esac
  done
  return 1
}
if [ "$WOULD_REFUSE" = "0" ]; then
  select_probe_path || refuse "no password-protected TCP path was found on $CONTAINER: the new password could not be proven (nothing was changed)"
fi

# ---- --check: read-only, nothing is changed below ----------------------------------------------
if [ "$CHECK" = "1" ]; then
  echo "=== CHECK | container $CONTAINER | database $DB | action: rotate the password of $ROLE"
  echo "  role                 : $shape"
  echo "  member of store_fleet: $( [ "$member" = "1" ] && echo yes || echo no )"
  echo "  server settings      : $settings"
  [ -z "$PROBE_PATH" ] || echo "  TCP path             : $PROBE_PATH is password-protected (a wrong password is refused)"
  echo "  open sessions        : $(sessions_of_role) under $ROLE (a rotation ends none)"
  echo "  password would go    : ${STORE_IN:-NOWHERE: --store-in is mandatory}$( [ -n "$IGNORED" ] && echo " ($IGNORED)")"
  if [ -n "$OLD" ] && [ -n "$PROBE_PATH" ]; then
    line="$(tcp_auth "$ROLE" "$OLD" "$PROBE_PATH")"; v=$?
    case "$v" in
      0) echo "  stored value         : still accepted over TCP ($line) - it WOULD be proven refused after the rotation";;
      1) echo "  stored value         : REFUSED over TCP now: $STORE_IN is stale (the password of the role changed since it was written)";;
      *) echo "  stored value         : no verdict over TCP ($line)";;
    esac
  elif [ -n "$OLD" ]; then
    echo "  previous value       : a value is held in $STORE_IN, but no password-protected path exists to test it"
  elif [ -n "$STORE_IN" ] && [ -e "$STORE_IN" ]; then
    echo "  previous value       : $STORE_IN exists but was not accepted as this role's credentials (see above) - nothing to prove refused"
  else
    echo "  previous value       : none held by this lane${STORE_IN:+ ($STORE_IN does not exist)} - nothing to prove refused"
  fi
  if [ "$CONTAINER" = "postgres_production" ]; then echo "  NOTE                 : a rotation on $CONTAINER needs --allow-production; without it the run is refused."; fi
  [ -z "$PROBE_PATH" ] || echo "NOTE | this check left refusal lines for $ROLE in the server log (its wrong-password probe; two on a server with TLS, since sslmode=prefer retries in clear): count them as this check's."
  echo "NOTE | this is a read-only check: no role was changed, no file was written."
  if [ "$WOULD_REFUSE" != "0" ]; then echo "CHECK | the run would be REFUSED (see the WOULD BE REFUSED lines above) - exit 1"; exit 1; fi
  echo "CHECK | the run would act as described above"
  exit 0
fi

# ---- the rotation ------------------------------------------------------------------------------
sessions_before="$(sessions_of_role)"; case "$sessions_before" in ''|*[!0-9]*) sessions_before="?";; esac
new="$(docker exec "$CONTAINER" bash -c 'od -An -tx1 -N32 /dev/urandom | tr -d " \n"' 2>/dev/null | tr -d '\r\n')"
printf '%s' "$new" | grep -qE '^[0-9a-f]{64}$' || { echo "STOP | the generator did not return 32 bytes of hex - nothing changed"; exit 3; }

# The pending file FIRST: the password is on the disk before it is in force.
PENDING="$STORE_IN.pending"
ALTER_SENT=0
if ! ( umask 077; printf '# Seat credentials for the unified conversation store (#5072 option (c), step 2)\n# Server: pg.myia.io port 5432 (resolve the name, never an address) - database: %s\n# Reissued %s: the previous value of this role is no longer accepted\nPGUSER=%s\nPGPASSWORD=%s\n' "$DB" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$ROLE" "$new" > "$PENDING" ) 2>/dev/null \
   || ! grep -qE "^PGPASSWORD=$new\$" "$PENDING" 2>/dev/null; then
  echo "STOP | the password could not be written to $PENDING as expected: nothing changed"
  rm -f "$PENDING"; exit 3
fi
MODE="$(stat -c '%a' "$PENDING" 2>/dev/null)"; MODE="${MODE:-unknown}"
echo "INFO | the pending file $PENDING holds the password of this run (umask 077 applied, mode read back: $MODE): it is renamed over $STORE_IN at the end"
# After a call whose outcome is unknown, the SERVER alone says which value is in force. A
# refusal is asked for twice, 2 s apart: the session that carried the change may be finishing.
new_in_force() {
  local v
  tcp_auth "$ROLE" "$new" "$PROBE_PATH" >/dev/null 2>&1; v=$?
  if [ "$v" -eq 1 ]; then sleep 2; tcp_auth "$ROLE" "$new" "$PROBE_PATH" >/dev/null 2>&1; v=$?; fi
  case "$v" in 0) echo in-force;; 1) echo not-in-force;; *) echo unknown;; esac
}
ALTER_STARTED=0
ALTER_SENT=0
on_signal() {
  if [ "$ALTER_STARTED" != "1" ]; then rm -f "$PENDING"; echo "STOP | interrupted before the change was sent: the pending file was removed, nothing changed"; exit 130; fi
  if [ "$ALTER_SENT" = "1" ]; then echo "STOP | interrupted after the change: the new password IS in force and sits in $PENDING - prove it, then rename that file over $STORE_IN by hand"; exit 130; fi
  case "$(new_in_force)" in
    in-force)     echo "STOP | interrupted while the change was being sent, and the new password IS in force (proven over TCP). It is NOT handed over and sits in $PENDING: read it, then rename it over $STORE_IN by hand";;
    not-in-force) rm -f "$PENDING"; echo "STOP | interrupted while the change was being sent; the new password is refused over TCP, so it is NOT in force. The pending file was removed: nothing changed, the run can be started again";;
    *)            echo "STOP | interrupted while the change was being sent, and the server gave no verdict on the new password: it MAY be in force. It sits in $PENDING - prove it over TCP, then rename it over $STORE_IN by hand, or remove it if it is refused";;
  esac
  exit 130
}
trap on_signal INT TERM HUP

ALTER_STARTED=1
err="$(printf "SET log_statement = 'none'; SET log_min_duration_statement = -1; ALTER ROLE %s WITH PASSWORD '%s';\n" "$ROLE_SQL" "$new" \
  | timeout "$EXEC_TIMEOUT" docker exec -i "$CONTAINER" psql -X -q -At -v ON_ERROR_STOP=1 -h /var/run/postgresql -U store_admin -d postgres 2>&1)"; rc=$?
# Never on the client's exit code alone: a call can fail, be cut, or lose its connection AFTER
# the server applied the statement. The server is asked.
if [ "$rc" -ne 0 ]; then
  detail="$(printf '%s' "$err" | sed "s/$new/<redacted>/g" | head -n 1 | cut -c1-140)$( [ "$rc" = 124 ] && printf ' [124 = cut at %s s]' "$EXEC_TIMEOUT" )"
  unset err
  case "$(new_in_force)" in
    in-force)
      echo "STOP | the call that carried the change failed (psql rc=$rc): $detail"
      echo "STOP | but the new password IS in force (proven over TCP). It is NOT handed over and sits in $PENDING (mode read back: $MODE): a human must look. Read it, then rename it over $STORE_IN by hand before any rerun."; exit 4;;
    not-in-force)
      echo "STOP | the password change FAILED, so it is not in force (psql rc=$rc, and the new password is refused over TCP): $detail"
      rm -f "$PENDING"; exit 3;;
    *)
      echo "STOP | the call that carried the change failed (psql rc=$rc): $detail"
      echo "STOP | and the server gave no verdict on the new password: it MAY be in force and sits in $PENDING (mode read back: $MODE). Prove it over TCP, then rename it over $STORE_IN by hand, or remove it if it is refused."; exit 4;;
  esac
fi
ALTER_SENT=1
[ -z "$err" ] || echo "INFO | the server said, and it is not a failure (password redacted): $(printf '%s' "$err" | sed "s/$new/<redacted>/g" | head -n 1 | cut -c1-140)"
unset err

stop5() { echo "STOP | the password IS set, but $1. It sits in $PENDING (mode read back: $MODE): a human must look. Read it, then remove it by hand before any rerun."; exit 5; }
mode_note() {   # $1 = file, $2 = mode read back after chmod 600
  [ "$2" = "600" ] || echo "NOTE | chmod 600 was asked for $1 and the filesystem reports mode $2: it ignores chmod (Git Bash mounts NTFS with noacl). The file keeps the NTFS permissions inherited from its directory - read them with: icacls <its directory>"
}
line="$(tcp_auth "$ROLE" "$new" "$PROBE_PATH")"; v=$?
if [ "$v" -eq 0 ]; then
  echo "PASS | the new password opens a session over TCP ($PROBE_PATH) | $line"
else
  echo "STOP | $line"
  echo "STOP | the new password IS set but was not proven over TCP (verdict $v: 1 = refused, 2 = no verdict after 3 attempts, 3 = a statement failed). It is NOT handed over and sits in $PENDING. Remove that file by hand (it holds a value that IS in force), then rerun to set another password."
  exit 4
fi
first_table="$(db_q "select c.relname from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='public' and c.relkind='r' order by c.relname limit 1" | tr -d '\r')"
if [ -n "$first_table" ]; then
  read_out="$(tcp_auth "$ROLE" "$new" "$PROBE_PATH" "select count(*) from \"$first_table\"")"; v=$?
  case "$v:$read_out" in
    0:[0-9]*) echo "PASS | the seat role reads a real table ($first_table) with the new credentials: $read_out rows";;
    *) stop5 "a rights proof failed with the new credentials (reading $first_table): $(printf '%s' "$read_out" | sed "s/$new/<redacted>/g" | head -n 1 | cut -c1-120)";;
  esac
else
  echo "INFO | no ordinary table in schema public: the read proof is skipped"
fi

# ---- hand it over: the pending file is renamed over the destination ----------------------------
mv -f "$PENDING" "$STORE_IN" || stop5 "it could not be handed over to $STORE_IN"
if [ "$(tr -d '\r' < "$STORE_IN" | grep -c -x -F "PGPASSWORD=$new")" = "1" ] && [ "$(tr -d '\r' < "$STORE_IN" | grep -c -x -F "PGUSER=$ROLE")" = "1" ]; then
  chmod 600 "$STORE_IN" 2>/dev/null
  MODE="$(stat -c '%a' "$STORE_IN" 2>/dev/null)"; MODE="${MODE:-unknown}"
  echo "PASS | handed over | $STORE_IN holds PGUSER and PGPASSWORD for $ROLE (mode read back: $MODE, $IGNORED), value never shown"
  mode_note "$STORE_IN" "$MODE"
else
  stop5 "$STORE_IN does not hold the new credentials as expected"
fi

if [ -n "$OLD" ] && [ "$OLD" != "$new" ]; then
  tcp_auth "$ROLE" "$OLD" "$PROBE_PATH" >/dev/null 2>&1; v=$?
  case "$v" in
    0) echo "FAIL | the PREVIOUS password is still accepted over TCP"; unset new OLD; exit 6;;
    1) echo "PASS | the previous password is refused over TCP ($PROBE_PATH)";;
    *) echo "INFO | no verdict on the previous password (v=$v): neither proven nor refused";;
  esac
else
  echo "INFO | no previous value held by this lane to test ($STORE_IN did not exist): read the refusals of stale clients in the server log"
fi
unset new OLD
echo "INFO | sessions of $ROLE: $sessions_before before, $(sessions_of_role) after. This run ends none: a client that reconnects with the previous value is refused until it reloads its credentials"
echo "ROTATED | $ROLE on $CONTAINER at $(date -u +%Y-%m-%dT%H:%M:%SZ) | new credentials in $STORE_IN"
exit 0
