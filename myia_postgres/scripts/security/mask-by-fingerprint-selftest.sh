#!/usr/bin/env bash
# mask-by-fingerprint-selftest.sh - the SQL port of mask-by-fingerprint against the scanner's regexes.
#
# Why: the masking functions port the four candidate patterns of the read-only scanner (JavaScript). Two
# engines do not read the same pattern the same way (\s is not the same set of characters, a value glued to
# another one needs a second pass). This test compares them on fake values and must end with 0 difference
# before the tool is trusted on the store. It caught both defects of the first port (29/12/2026).
#
# usage:
#   bash mask-by-fingerprint-selftest.sh --container NAME [--admin-role postgres] [--work-dir DIR]
#     --container     a throwaway PostgreSQL 18 (the corpus is a session table, the functions are session
#                     functions: nothing of the database is read or written). Never needed on the store.
#     --work-dir      where the corpus and the outputs go (default: <repo>/.tmp/selftest)
# Needs python and node. Prints labels and counts only; the values are fake.
#
# exit: 0 no difference, 0 string with a value left after the mask; 1 usage; 2 the server refused;
#       3 a difference.
set -euo pipefail
here="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
container='' role=postgres work=''
usage() { sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }
while [ $# -gt 0 ]; do
  case "$1" in
    --container) container="$2"; shift 2 ;;
    --admin-role) role="$2"; shift 2 ;;
    --work-dir) work="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done
if [ -z "$container" ]; then echo "missing --container" >&2; usage >&2; exit 1; fi
if [ -z "$work" ]; then work="$(dirname "$(dirname "$(dirname "$here")")")/.tmp/selftest"; fi
mkdir -p "$work"
self="$here/mask-by-fingerprint-selftest"

python -I "$self.py" "$work"
node "$self.mjs" names "$work/synth-corpus.json" "$work/fp-test.txt" "$work/synth-js-names.json"
# The SQL parts are sent without any carriage return, whatever the line endings of the working copy.
part() { tr -d '\r' < "$here/$1"; }
status=0
{
  part mask-by-fingerprint-01-fp.sql
  cat "$work/fp-test.txt"
  printf '\\.\n'
  printf 'CREATE TEMP TABLE synth(i int, t text);\n\\copy synth FROM STDIN WITH (FORMAT csv)\n'
  cat "$work/synth.csv"
  printf '\\.\n'
  part mask-by-fingerprint-03-funcs.sql
  part mask-by-fingerprint-selftest-queries.sql
} | docker exec -i "$container" psql -U "$role" -d postgres -At -v ON_ERROR_STOP=1 > "$work/synth-sql.out" 2> "$work/synth-sql.err" || status=$?
echo "psql exit $status (0 expected), error output $(wc -c < "$work/synth-sql.err") bytes"
if [ "$status" -ne 0 ]; then exit 2; fi
python -I "$self-compare.py" extract "$work"
node "$self.mjs" after "$work/synth-masked.json" "$work/fp-test.txt" "$work/synth-js-after.json"
python -I "$self-compare.py" compare "$work" || exit 3
