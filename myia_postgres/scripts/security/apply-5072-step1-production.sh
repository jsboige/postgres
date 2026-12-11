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
set -uo pipefail
export MSYS_NO_PATHCONV=1            # Git Bash would rewrite container paths into Windows paths

HERE="$(dirname "$0")"
CONTAINER="${PG_CONTAINER:-postgres_production}"
ENV_FILE="$(dirname "$HERE")/../.env"
MODE="${1:-check}"

case "$MODE" in check|apply|status|probe|rollback) ;; *) echo "usage: $0 check|apply|status|probe|rollback"; exit 2;; esac
# Interlock (exercise of 2026-12-11): apply captures a password FROM the container and stores it
# in the production env file. A non-default container would therefore store a foreign password.
if [ "$MODE" = "apply" ] && [ "$CONTAINER" != "postgres_production" ]; then
  echo "REFUSED | apply with container $CONTAINER would store that container's password in the production env file"
  exit 3
fi
[ -f "$ENV_FILE" ] || { echo "REFUSED | env file absent"; exit 3; }
git -C "$(dirname "$HERE")/../.." check-ignore -q -- "$ENV_FILE" || { echo "REFUSED | env file is not ignored by git"; exit 3; }

if [ "$MODE" = "probe" ]; then
  ADMIN_PW="$(grep -E '^STORE_ADMIN_PASSWORD=[0-9a-f]{64}$' "$ENV_FILE" | head -n 1 | cut -d= -f2-)"
  if [ -n "$ADMIN_PW" ]; then export ADMIN_PW; else echo "INFO | no administration password stored yet: P20 will be skipped"; fi
fi

if [ "$MODE" != "apply" ]; then
  tr -d '\r' < "$HERE/apply-5072-step1.sh" | docker exec -i ${ADMIN_PW:+-e ADMIN_PW} "$CONTAINER" bash -s -- "$MODE"
  exit "${PIPESTATUS[1]}"
fi

# ---- apply ------------------------------------------------------------------------------
fleet_line_before="$(grep -E '^POSTGRES_PASSWORD=' "$ENV_FILE" | head -n 1)"   # memory only
out="$(tr -d '\r' < "$HERE/apply-5072-step1.sh" | docker exec -i "$CONTAINER" bash -s -- apply)"; rc=$?
printf '%s\n' "$out" | grep -v '^STORE_ADMIN_PASSWORD='
new_line="$(printf '%s\n' "$out" | grep -E '^STORE_ADMIN_PASSWORD=[0-9a-f]{64}$' | head -n 1)"
unset out

if [ "$rc" -ne 0 ] || [ -z "$new_line" ]; then
  echo "NOT STORED | apply rc=$rc, password line $([ -n "$new_line" ] && echo present || echo absent)"
  unset new_line fleet_line_before
  echo "apply rc=$rc at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  exit "$rc"
fi

# Atomic replace (review of 2026-12-11: the previous `{ ...; } > file` truncated the env file
# in place, and an ALERT still returned 0). Written aside in the gitignored scratch directory
# on the same volume, checked, then renamed over. Any failure exits 5 - never a silent success.
REPO_ROOT="$(cd "$(dirname "$HERE")/../.." && cygpath -m .)"
tmpdir="$REPO_ROOT/.tmp"
[ -d "$tmpdir" ] || { echo "ALERT  | $tmpdir is absent: refusing a non-atomic write of the env file"; exit 5; }
git -C "$REPO_ROOT" check-ignore -q -- "$tmpdir/probe" 2>/dev/null || { echo "ALERT  | $tmpdir is not ignored by git: refusing a non-atomic write of the env file"; exit 5; }
[ "$(stat -c %d "$tmpdir")" = "$(stat -c %d "$(dirname "$ENV_FILE")")" ] || { echo "ALERT  | scratch and env file are not on the same volume: refusing a non-atomic write"; exit 5; }
tmp="$tmpdir/env-apply.$$.tmp"
( umask 077; { grep -v '^STORE_ADMIN_PASSWORD=' "$ENV_FILE" | tr -d '\r'; printf '%s\n' "$new_line"; } > "$tmp" ) \
  && mv -f "$tmp" "$ENV_FILE" || { rm -f "$tmp"; echo "ALERT  | could not replace the env file - it still holds its previous content"; exit 5; }
fleet_line_after="$(grep -E '^POSTGRES_PASSWORD=' "$ENV_FILE" | head -n 1)"
if [ "$fleet_line_after" = "$fleet_line_before" ] && [ "$(grep -c -E '^STORE_ADMIN_PASSWORD=[0-9a-f]{64}$' "$ENV_FILE")" = "1" ]; then
  echo "STORED | administration password written to the env file by a rename (fleet line unchanged, value never shown)"
else
  echo "ALERT  | the env file did not come out as expected - check it by hand (names only: the guard's --project mode)"
  exit 5
fi
unset new_line fleet_line_before fleet_line_after
echo "apply rc=$rc at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
exit "$rc"
