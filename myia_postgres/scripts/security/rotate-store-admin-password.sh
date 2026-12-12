#!/usr/bin/env bash
# Rotates the TCP password of the administration role `store_admin`
# (lane myia-ai-01:postgres, roo-extensions#5072 option (c), step 1).
#
#   bash myia_postgres/scripts/security/rotate-store-admin-password.sh [--check] [--env-file PATH]
#
#   default  : a new password comes from the operating system's generator (/dev/urandom, 32 bytes =
#              64 hex chars); it is set over the local socket, proven over TCP, stored in the
#              gitignored env file by a rename, then the previous value is proven refused
#   --check  : read-only: proves the STORED value still authenticates over TCP
#
# Environment: PG_CONTAINER (default postgres_production), PG_DB (default unified_store).
# --env-file is for rehearsals on a throwaway container; that file must be ignored by git, like
# the real one.
#
# Why: the first administration password was derived from md5(random()), which is not a
# cryptographic generator (independent review, 2026-12-11).
#
# What never happens: no secret is printed, put on a command line, or written inside the container.
# A password travels through pipes only. The server cannot log one set by this script: the script
# refuses to run unless log_statement is none and log_min_duration_statement is -1, and a
# statement that FAILS is logged with its text but has no effect - that password is not in force.
#
# A login attempt can also come back with NO verdict (connection refused, prompt with no
# terminal...). Measured on a throwaway container on 2026-12-11: some exec sessions returned
# "no password supplied" (the password was never delivered) for a valid value, and the same calls
# worked on retry. tcp_auth therefore retries a no-verdict; it is never reported as "refused".
#
# exit 0 rotated (or --check proven)
#      1 --check: the stored value is refused, or no verdict (the line says which)
#      2 usage
#      3 refused, or the change failed (nothing in force, env file untouched)
#      4 password set but not proven over TCP (env file untouched: it holds a value that is no
#        longer valid; the local socket still trusts - rerun to set another password)
#      5 password set and proven, but the env file does not hold it - rerun
#      6 stored, but the previous value is still accepted
set -uo pipefail
export MSYS_NO_PATHCONV=1      # Git Bash would rewrite container paths into Windows paths

# Absolute, from THIS script's location (second independent review, 2026-12-11, finding 1):
# "cd <dir> && cygpath -m ." returns "." on this host, i.e. the launch directory, which is the
# wrong root when the script is launched from anywhere but the repository root.
abs_dir() { if command -v cygpath >/dev/null 2>&1; then cygpath -am "$1"; else (cd "$1" && pwd); fi; }
HERE="$(abs_dir "$(dirname "$0")")"
APP_ROOT="$(dirname "$(dirname "$HERE")")"
REPO_ROOT="$(dirname "$APP_ROOT")"
[ -f "$REPO_ROOT/myia_postgres/scripts/security/rotate-store-admin-password.sh" ] || { echo "REFUSED | the repository root was not resolved from this script's location (got '$REPO_ROOT')"; exit 3; }
case "$REPO_ROOT" in [A-Za-z]:/*|/*) ;; *) echo "REFUSED | the repository root is not an absolute path (got '$REPO_ROOT')"; exit 3;; esac
CONTAINER="${PG_CONTAINER:-postgres_production}"
DB="${PG_DB:-unified_store}"
ADMIN_ROLE=store_admin
SOCK=/var/run/postgresql
ADMIN_LINE='^STORE_ADMIN_PASSWORD=[0-9a-f]{64}$'
MODE=rotate
ENV_FILE="$APP_ROOT/.env"
ENV_EXPLICIT=0
while [ $# -gt 0 ]; do
  case "$1" in
    --check)    MODE=check;;
    --env-file) ENV_FILE="${2:-}"; ENV_EXPLICIT=1; shift;;
    *) echo "usage: $0 [--check] [--env-file PATH]"; exit 2;;
  esac
  shift
done

# Interlock, added after the exercise of 2026-12-11: a rehearsal env file combined with the
# DEFAULT container silently aims at production (four rotations went there). A rehearsal must
# name its container explicitly.
if [ "$ENV_EXPLICIT" = "1" ] && [ -z "${PG_CONTAINER:-}" ]; then
  echo "REFUSED | --env-file given without PG_CONTAINER: a rehearsal must name its container explicitly"
  exit 3
fi
# The other side of that interlock (third independent review, 2026-12-12, finding 17): the
# PRODUCTION container with ANOTHER env file than myia_postgres/.env. The password would be
# rotated on production and the new value stored elsewhere: myia_postgres/.env would stay stale
# ("PASS | stored"), and with it every loopback proof of the cap script on production.
ENV_GIVEN="$(abs_dir "$(dirname "$ENV_FILE")")/$(basename "$ENV_FILE")"
if [ "$ENV_EXPLICIT" = "1" ] && [ "$CONTAINER" = "postgres_production" ] && [ "$ENV_GIVEN" != "$APP_ROOT/.env" ]; then
  echo "REFUSED | postgres_production with another env file than $APP_ROOT/.env: the new password would be stored elsewhere and the production file would stay stale (nothing changed)"
  exit 3
fi

stored() { grep -E "$ADMIN_LINE" "$1" | head -n 1 | cut -d= -f2- | tr -d '\r'; }

# Runs INSIDE the container as ONE argument of bash -c (so it holds no single quote): $1 = role,
# $2 = database, $3 = path (own-ip or loopback). Reads the password on the first line of stdin,
# the statement to run on the next line. TCP on the chosen address (scram-sha-256).
TCP_HELPER='IFS= read -r PGPASSWORD; export PGPASSWORD; case "$3" in loopback) IP=127.0.0.1;; *) IP=$(hostname -i 2>/dev/null | tr " " "\n" | grep -v "^127\." | head -n 1); [ -n "$IP" ] || IP=127.0.0.1;; esac; exec psql -X -q -At -v ON_ERROR_STOP=1 "host=$IP port=5432 dbname=$2 user=$1 sslmode=prefer connect_timeout=8" -f -'
TCP_SQL="select 'AUTH-OK '||current_user||case when (select rolsuper from pg_roles where rolname=current_user) then ' super' else ' not-super' end||case when (select ssl from pg_stat_ssl where pid=pg_backend_pid()) then ' tls' else ' plain' end;"

# tcp_auth ROLE PASSWORD PATH : prints one line without a secret.
# returns 0 = AUTH-OK, 1 = the server refused the credentials, 2 = no verdict (never a refusal).
# A no-verdict is retried up to 3 times: measured on 2026-12-11, some exec sessions answered
# "no password supplied" (client side, password never delivered) for a valid value.
tcp_auth() {
  local out rc try
  for try in 1 2 3; do
    out="$({ printf '%s\n' "$2"; printf '%s\n' "$TCP_SQL"; } | docker exec -i "$CONTAINER" bash -c "$TCP_HELPER" -- "$1" "$DB" "$3" 2>&1)"; rc=$?
    case "$out" in
      AUTH-OK\ *) printf '%s\n' "$out"; return 0;;
      *"password authentication failed"*) echo "AUTH-REFUSED ($1 over TCP, $3)"; return 1;;
    esac
    [ "$try" -eq 3 ] || sleep 1
  done
  echo "AUTH-ERROR ($1 over TCP, $3) rc=$rc after 3 attempts: $(printf '%s' "$out" | head -n 1 | cut -c1-110)"
  return 2
}

# ---- the path that carries the proof ---------------------------------------------------------
# Two paths can carry a password proof, and which one is password-protected DEPENDS on the
# #5072 (b) cap:
#   own-ip   : the container's own address - the way an outside client reaches the server
#              through the published port. Password-protected today; REFUSED once the cap is
#              in force (the administration role is not on the public surface any more).
#   loopback : 127.0.0.1 inside the container - TRUSTED today (the hba rule grants trust), so a
#              proof taken there would be VACUOUS; password-protected once the cap is in force.
# The path is therefore CHOSEN BY MEASUREMENT, never assumed: a deliberately wrong password
# must come back refused with "password authentication failed". A path that accepts the wrong
# password proves nothing and is not used.
PROBE_PATH=""
select_probe_path() {
  local p
  for p in own-ip loopback; do
    tcp_auth "$ADMIN_ROLE" "definitely-not-the-password-000000000000" "$p" >/dev/null 2>&1
    case "$?" in
      1) PROBE_PATH="$p"; echo "PATH | $p is password-protected (a wrong password is refused)"; return 0;;
      0) echo "PATH | $p accepts ANY password (trust): it cannot carry a proof";;
      *) echo "PATH | $p gave no verdict";;
    esac
  done
  return 1
}

# ---- preconditions (all read-only) --------------------------------------------------------
[ -f "$ENV_FILE" ] || { echo "REFUSED | env file absent: $ENV_FILE"; exit 3; }
git -C "$REPO_ROOT" check-ignore -q -- "$ENV_FILE" 2>/dev/null || { echo "REFUSED | $ENV_FILE is not ignored by git"; exit 3; }
[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" = "true" ] || { echo "REFUSED | container $CONTAINER is not running"; exit 3; }

if [ "$MODE" = "check" ]; then
  s="$(stored "$ENV_FILE")"
  [ -n "$s" ] || { echo "CHECK | FAIL | no STORE_ADMIN_PASSWORD line (64 hex chars) in $ENV_FILE"; exit 1; }
  select_probe_path || { echo "CHECK | ERROR | no password-protected path was found: the stored value cannot be proven"; exit 1; }
  line="$(tcp_auth "$ADMIN_ROLE" "$s" "$PROBE_PATH")"; v=$?
  [ "$v" -eq 0 ] && { echo "CHECK | PASS | $line"; exit 0; }
  [ "$v" -eq 1 ] && { echo "CHECK | FAIL | $line"; exit 1; }
  echo "CHECK | ERROR | $line - no verdict, neither proven nor refused"
  exit 1
fi

pre="$(docker exec "$CONTAINER" psql -X -q -At -h "$SOCK" -U "$ADMIN_ROLE" -d postgres \
  -c "select 'role='||rolname||' super='||rolsuper||' login='||rolcanlogin from pg_roles where rolname='$ADMIN_ROLE'" \
  -c "select 'log_statement='||current_setting('log_statement')||' min_duration='||current_setting('log_min_duration_statement')||' encryption='||current_setting('password_encryption')" \
  -c "select 'client_sessions='||count(*) from pg_stat_activity where usename='$ADMIN_ROLE' and backend_type='client backend' and pid<>pg_backend_pid()" 2>&1)"
printf '%s\n' "$pre" | sed 's/^/INFO | /'
case "$pre" in
  *"role=$ADMIN_ROLE super=true login=true"*"log_statement=none min_duration=-1 encryption=scram-sha-256"*) ;;
  *) echo "REFUSED | preconditions not met: $ADMIN_ROLE must be a login superuser, log_statement none, log_min_duration_statement -1, password_encryption scram-sha-256"; exit 3;;
esac

# ---- a new password from the operating system's generator ---------------------------------
old="$(stored "$ENV_FILE")"      # empty on a rebuilt instance
new="$(docker exec "$CONTAINER" bash -c 'od -An -tx1 -N32 /dev/urandom | tr -d " \n"' 2>/dev/null | tr -d '\r\n')"
printf '%s' "$new" | grep -qE '^[0-9a-f]{64}$' || { echo "STOP | the generator did not return 32 bytes of hex - nothing changed"; exit 3; }

# ---- set it over the local socket: the statement goes in on a pipe --------------------------
err="$(printf "ALTER ROLE %s WITH PASSWORD '%s';\n" "$ADMIN_ROLE" "$new" \
  | docker exec -i "$CONTAINER" psql -X -q -At -v ON_ERROR_STOP=1 -h "$SOCK" -U "$ADMIN_ROLE" -d postgres 2>&1)"; rc=$?
# Decided on the exit code ALONE (second review, finding 9): the previous test also looked at
# the output, so a server NOTICE made it claim "not in force" while the password WAS in force,
# and the env file stayed stale.
if [ "$rc" -ne 0 ]; then
  echo "STOP | the password change FAILED, so it is not in force (psql rc=$rc): $(printf '%s' "$err" | sed "s/$new/<redacted>/g" | head -n 1 | cut -c1-140)"
  exit 3
fi
[ -z "$err" ] || echo "INFO | the server said, and it is not a failure (password redacted): $(printf '%s' "$err" | sed "s/$new/<redacted>/g" | head -n 1 | cut -c1-140)"

# ---- prove it the way an administration client connects ------------------------------------
select_probe_path || { echo "STOP | no password-protected path was found: the new password cannot be proven (it IS set, $ENV_FILE is untouched). Rerun to set another password."; exit 4; }
line="$(tcp_auth "$ADMIN_ROLE" "$new" "$PROBE_PATH")"; v=$?
if [ "$v" -eq 0 ]; then
  echo "PASS | the new password authenticates over TCP ($PROBE_PATH) | $line"
else
  echo "STOP | $line"
  echo "STOP | the new password IS set but was not proven over TCP (verdict $v: 1 = refused, 2 = no verdict). $ENV_FILE is untouched and still holds the previous value, which is no longer valid. The local socket still trusts: rerun to set another password."
  exit 4
fi

# ---- store it: same content, one line replaced; written aside, then renamed over ------------
fleet_before="$(grep -E '^POSTGRES_PASSWORD=' "$ENV_FILE" | tr -d '\r')"
tmpdir="$REPO_ROOT/.tmp"
stop5() { echo "STOP | password set and proven over TCP, but NOT stored: $1 - rerun the rotation"; exit 5; }
[ -d "$tmpdir" ] || stop5 "$tmpdir is absent"
git -C "$REPO_ROOT" check-ignore -q -- "$tmpdir/probe" 2>/dev/null || stop5 "$tmpdir is not ignored by git"
[ "$(stat -c %d "$tmpdir")" = "$(stat -c %d "$(dirname "$ENV_FILE")")" ] || stop5 "$tmpdir and the env file are not on the same volume"
tmp="$tmpdir/env-rotate.$$.tmp"
( umask 077; { grep -v -E '^STORE_ADMIN_PASSWORD=' "$ENV_FILE" | tr -d '\r'; printf 'STORE_ADMIN_PASSWORD=%s\n' "$new"; } > "$tmp" ) || stop5 "cannot write the temporary file"
if [ "$(grep -c -E '^STORE_ADMIN_PASSWORD=' "$tmp")" = "1" ] && [ "$(stored "$tmp")" = "$new" ] \
   && [ "$(grep -E '^POSTGRES_PASSWORD=' "$tmp")" = "$fleet_before" ]; then
  :
else
  rm -f "$tmp"; stop5 "the temporary file did not come out as expected"
fi
mv -f "$tmp" "$ENV_FILE" || { rm -f "$tmp"; stop5 "the rename over the env file failed"; }
if [ "$(stored "$ENV_FILE")" = "$new" ] && [ "$(grep -c -E '^STORE_ADMIN_PASSWORD=' "$ENV_FILE")" = "1" ] \
   && [ "$(grep -E '^POSTGRES_PASSWORD=' "$ENV_FILE" | tr -d '\r')" = "$fleet_before" ]; then
  echo "PASS | stored | $ENV_FILE replaced by a rename: administration password line updated (64 hex chars), fleet line unchanged, value never shown"
else
  stop5 "$ENV_FILE does not hold the new password"
fi

# ---- prove the previous value no longer opens anything -------------------------------------
if [ -n "$old" ] && [ "$old" != "$new" ]; then
  tcp_auth "$ADMIN_ROLE" "$old" "$PROBE_PATH" >/dev/null 2>&1; v=$?
  case "$v" in
    0) echo "FAIL | the PREVIOUS password is still accepted over TCP"; unset new old; exit 6;;
    1) echo "PASS | the previous password is refused over TCP ($PROBE_PATH)";;
    *) echo "INFO | no verdict on the previous password (v=$v: neither proven nor refused) - not claimed either way";;
  esac
else
  echo "INFO | no different previous value to test (none stored in 64-hex form)"
fi
unset new old
echo "ROTATED | $ADMIN_ROLE password rotated at $(date -u +%Y-%m-%dT%H:%M:%SZ) | container $CONTAINER"
exit 0
