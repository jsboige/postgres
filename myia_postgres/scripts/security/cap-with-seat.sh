#!/usr/bin/env bash
# Hands the cap script the password of ONE seat - read from that seat's credentials file - and
# runs it. Nothing is printed: the password travels through the environment (PG_PROBE_PASSWORD).
#
#   bash myia_postgres/scripts/security/cap-with-seat.sh <seat credentials file> <role> <arguments of apply-5072-step2-hba.sh>
#
# Example - the cap is installed with the pilot seat on its access list, and that seat is proven
# over the public port with its own password:
#   bash myia_postgres/scripts/security/cap-with-seat.sh <file> seat.<machine>.<workspace> \
#        --apply --container postgres_production --allow-role seat.<machine>.<workspace> \
#        --probe-role seat.<machine>.<workspace> --allow-production
#
# Why a script: the credentials file is written by create-seat-role.sh (--store-in) and holds a
# PGUSER line and a PGPASSWORD line. Reading it "by hand" means either printing the value or
# leaving it in a command history. Here the role named on the command line must be the one the
# file holds: a mismatch is refused before anything runs.
# The file is never shown, copied or changed. A seat whose file is lost is not probed this way:
# it is removed and created again (create-seat-role.sh --remove, then a creation).
#
# exit 2 = usage, 3 = refused (nothing was run), else the cap script's own code.
set -uo pipefail
export MSYS_NO_PATHCONV=1      # Git Bash would rewrite container paths into Windows paths

[ $# -ge 3 ] || { echo "usage: $0 <seat credentials file> <role> <arguments of apply-5072-step2-hba.sh>"; exit 2; }
file="$1"; role="$2"; shift 2
[ -f "$file" ] || { echo "REFUSED | $file is absent (nothing was run)"; exit 3; }
u="$(grep -E '^PGUSER=' "$file" | head -n 1 | cut -d= -f2- | tr -d '\r')"
pw="$(grep -E '^PGPASSWORD=' "$file" | head -n 1 | cut -d= -f2- | tr -d '\r')"
[ -n "$u" ] && [ -n "$pw" ] || { echo "REFUSED | $file does not hold a PGUSER line and a PGPASSWORD line (nothing was run)"; exit 3; }
[ "$u" = "$role" ] || { echo "REFUSED | $file holds the credentials of $u, not of $role (nothing was run)"; exit 3; }

abs_dir() { if command -v cygpath >/dev/null 2>&1; then cygpath -am "$1"; else (cd "$1" && pwd); fi; }
HERE="$(abs_dir "$(dirname "$0")")"
HBA_SCRIPT="$HERE/apply-5072-step2-hba.sh"
[ -f "$HBA_SCRIPT" ] || { echo "REFUSED | $HBA_SCRIPT is absent (nothing was run)"; exit 3; }
echo "SEAT | $file holds the credentials of $u"
export PG_PROBE_PASSWORD="$pw"
exec bash "$HBA_SCRIPT" "$@"
