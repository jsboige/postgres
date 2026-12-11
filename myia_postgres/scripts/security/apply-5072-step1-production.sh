#!/usr/bin/env bash
# PRODUCTION launcher for apply-5072-step1.sh (lane myia-ai-01:postgres, roo-extensions#5072 option (c), step 1).
#
#   bash myia_postgres/scripts/security/apply-5072-step1-production.sh check|apply|status|probe|rollback
#
# Why a launcher: the change script runs inside the container and, on apply, prints the new
# administration password on one line. This launcher is the only place that line is handled:
#   - apply : everything except that line is shown; the line is written to the gitignored env file
#            (STORE_ADMIN_PASSWORD=...), only when apply succeeded; no value is ever printed;
#   - probe : that password is read from the env file straight into the probe process environment
#            (ADMIN_PW) to prove the admin can authenticate over TCP - again never printed;
#   - the env file is refused unless git ignores it, and its POSTGRES_PASSWORD line is verified
#     unchanged after the write (compared in memory).
# The change script itself is fed to the container on stdin: nothing is written inside it.
#
# Second independent review (2026-12-11), findings closed here:
#   1. the storage preconditions run BEFORE apply: a run that cannot store the new password must
#      not set it. The repository root is resolved from THIS script's location - "cygpath -m ."
#      returns "." on this host, i.e. the launch directory (measured), which is the wrong root
#      when the script is launched from anywhere but the repository root;
#   2. the decision to store keys on the presence of the password LINE, never on the exit code:
#      the line is printed right after COMMIT, so its presence means the password IS in force;
#   6. the two reads of the env file tolerate a CR;
#   8. probe passes the production administration password to the production container only.
# A REHEARSAL names both its container and its env file: PG_CONTAINER=<name> PG_ENV_FILE=<path>
# (that file must be ignored by git, like the real one). Without PG_ENV_FILE, the env file is
# the one beside this script's directory tree: myia_postgres/.env.
#
# exit: the inner script's code, and
#       3 = refused before anything changed
#       5 = the password IS in force but was NOT stored (env file stale)
set -uo pipefail
export MSYS_NO_PATHCONV=1            # Git Bash would rewrite container paths into Windows paths

# The script's own directory, absolute, whatever the launch directory is.
abs_dir() { if command -v cygpath >/dev/null 2>&1; then cygpath -am "$1"; else (cd "$1" && pwd); fi; }
HERE="$(abs_dir "$(dirname "$0")")"                # .../myia_postgres/scripts/security
APP_ROOT="$(dirname "$(dirname "$HERE")")"          # .../myia_postgres
REPO_ROOT="$(dirname "$APP_ROOT")"                  # the repository root
[ -f "$REPO_ROOT/myia_postgres/scripts/security/apply-5072-step1.sh" ] || { echo "REFUSED | the repository root was not resolved from this script's location (got '$REPO_ROOT')"; exit 3; }
case "$REPO_ROOT" in [A-Za-z]:/*|/*) ;; *) echo "REFUSED | the repository root is not an absolute path (got '$REPO_ROOT')"; exit 3;; esac
CONTAINER="${PG_CONTAINER:-postgres_production}"
ENV_DEFAULT="$APP_ROOT/.env"
ENV_FILE="${PG_ENV_FILE:-$ENV_DEFAULT}"      # PG_ENV_FILE names the env file of a REHEARSAL
ENV_EXPLICIT=0; [ "$ENV_FILE" != "$ENV_DEFAULT" ] && ENV_EXPLICIT=1
MODE="${1:-check}"

case "$MODE" in check|apply|status|probe|rollback) ;; *) echo "usage: $0 check|apply|status|probe|rollback"; exit 2;; esac

# Interlock 1 (exercise of 2026-12-11): apply captures a password FROM the container and stores it
# in an env file. Two symmetrical refusals:
#   - the production container's password goes to the production env file, never anywhere else;
#   - another container's password never goes to the production env file. A rehearsal therefore
#     names its own env file (PG_ENV_FILE) together with its container (PG_CONTAINER).
if [ "$MODE" = "apply" ]; then
  if [ "$CONTAINER" != "postgres_production" ] && [ "$ENV_EXPLICIT" != "1" ]; then
    echo "REFUSED | apply with container $CONTAINER would store that container's password in the production env file (a rehearsal names its env file: PG_ENV_FILE)"
    exit 3
  fi
  if [ "$CONTAINER" = "postgres_production" ] && [ "$ENV_EXPLICIT" = "1" ]; then
    echo "REFUSED | apply on postgres_production with another env file: the PRODUCTION administration password would be stored outside the production env file"
    exit 3
  fi
fi
[ -f "$ENV_FILE" ] || { echo "REFUSED | env file absent"; exit 3; }
git -C "$REPO_ROOT" check-ignore -q -- "$ENV_FILE" || { echo "REFUSED | env file is not ignored by git"; exit 3; }

ADMIN_PW=""
if [ "$MODE" = "probe" ]; then
  ADMIN_PW="$(grep -E '^STORE_ADMIN_PASSWORD=[0-9a-f]{64}$' "$ENV_FILE" | tr -d '\r' | head -n 1 | cut -d= -f2-)"
  # Interlock 2 (review, finding 8): that password goes into a container's environment. The
  # PRODUCTION password goes to the production container only; a rehearsal names its own env file.
  if [ -n "$ADMIN_PW" ] && [ "$CONTAINER" != "postgres_production" ] && [ "$ENV_EXPLICIT" != "1" ]; then
    unset ADMIN_PW
    echo "REFUSED | probe with container $CONTAINER would pass the PRODUCTION administration password to another container"
    exit 3
  fi
  if [ -n "$ADMIN_PW" ]; then export ADMIN_PW; else echo "INFO | no administration password stored yet: P20 will be skipped"; fi
fi

if [ "$MODE" != "apply" ]; then
  tr -d '\r' < "$HERE/apply-5072-step1.sh" | docker exec -i ${ADMIN_PW:+-e ADMIN_PW} "$CONTAINER" bash -s -- "$MODE"
  exit "${PIPESTATUS[1]}"
fi

# ---- storage preconditions, BEFORE the change (review, finding 1) ---------------------------
# apply sets a new administration password in the database. A run that cannot store it must
# refuse to run: otherwise the password is in force and its only copy is lost.
tmpdir="$REPO_ROOT/.tmp"
[ -d "$tmpdir" ] || { echo "REFUSED | $tmpdir is absent: the new password could not be stored atomically - nothing changed"; exit 3; }
git -C "$REPO_ROOT" check-ignore -q -- "$tmpdir/probe" 2>/dev/null || { echo "REFUSED | $tmpdir is not ignored by git: the new password could not be stored - nothing changed"; exit 3; }
[ "$(stat -c %d "$tmpdir")" = "$(stat -c %d "$(dirname "$ENV_FILE")")" ] || { echo "REFUSED | scratch and env file are not on the same volume: the new password could not be stored atomically - nothing changed"; exit 3; }

# ---- apply ------------------------------------------------------------------------------
fleet_line_before="$(grep -E '^POSTGRES_PASSWORD=' "$ENV_FILE" | tr -d '\r' | head -n 1)"   # memory only
out="$(tr -d '\r' < "$HERE/apply-5072-step1.sh" | docker exec -i "$CONTAINER" bash -s -- apply)"; rc=$?
printf '%s\n' "$out" | grep -v '^STORE_ADMIN_PASSWORD='
new_line="$(printf '%s\n' "$out" | grep -E '^STORE_ADMIN_PASSWORD=[0-9a-f]{64}$' | head -n 1)"
unset out

# The decision to store keys on the LINE (review, finding 2). The inner script prints it right
# after COMMIT: a line means the password IS in force and must be kept, even when a later step
# of that script failed. No line: no new administration password is in force - and a zero exit
# code would then be a false success, so it is reported as 5.
if [ -z "$new_line" ]; then
  unset new_line fleet_line_before
  [ "$rc" -ne 0 ] || rc=5
  echo "NOT STORED | apply rc=$rc, no password line in the output - no new administration password is in force"
  echo "apply rc=$rc at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  exit "$rc"
fi

# Atomic replace (review of 2026-12-11: the previous `{ ...; } > file` truncated the env file
# in place, and an ALERT still returned 0). Written aside in the gitignored scratch directory
# on the same volume, checked, then renamed over. Any failure exits 5 - never a silent success:
# the password IS in force, and the env file is stale until it is stored.
tmp="$tmpdir/env-apply.$$.tmp"
( umask 077; { grep -v '^STORE_ADMIN_PASSWORD=' "$ENV_FILE" | tr -d '\r'; printf '%s\n' "$new_line"; } > "$tmp" ) \
  && mv -f "$tmp" "$ENV_FILE" || { rm -f "$tmp"; echo "ALERT  | could not replace the env file - it still holds its previous content, while the NEW password is in force"; exit 5; }
fleet_line_after="$(grep -E '^POSTGRES_PASSWORD=' "$ENV_FILE" | tr -d '\r' | head -n 1)"
if [ "$fleet_line_after" = "$fleet_line_before" ] && [ "$(grep -c -E '^STORE_ADMIN_PASSWORD=[0-9a-f]{64}$' "$ENV_FILE")" = "1" ]; then
  echo "STORED | administration password written to the env file by a rename (fleet line unchanged, value never shown)"
else
  echo "ALERT  | the env file did not come out as expected - check it by hand (names only: the guard's --project mode)"
  exit 5
fi
unset new_line fleet_line_before fleet_line_after
echo "apply rc=$rc at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
exit "$rc"
