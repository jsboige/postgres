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

if [ "$rc" -eq 0 ] && [ -n "$new_line" ]; then
  rest="$(grep -v '^STORE_ADMIN_PASSWORD=' "$ENV_FILE")"
  { printf '%s\n' "$rest"; printf '%s\n' "$new_line"; } > "$ENV_FILE"
  fleet_line_after="$(grep -E '^POSTGRES_PASSWORD=' "$ENV_FILE" | head -n 1)"
  if [ "$fleet_line_after" = "$fleet_line_before" ] && grep -qE '^STORE_ADMIN_PASSWORD=[0-9a-f]{64}$' "$ENV_FILE"; then
    echo "STORED | administration password written to the env file (2 lines, fleet line unchanged, value never shown)"
  else
    echo "ALERT  | the env file did not come out as expected - check it by hand (names only: the guard's --project mode)"
  fi
else
  echo "NOT STORED | apply rc=$rc, password line $([ -n "$new_line" ] && echo present || echo absent)"
fi
unset new_line fleet_line_before fleet_line_after
echo "apply rc=$rc at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
exit "$rc"
