#!/usr/bin/env bash
# mask-by-fingerprint.sh - mask in place, inside the server, the rows that carry a value given by its SHA-256.
#
# Why: jsboige/roo-extensions#5917 (29/12/2026, second pass 31/12/2026) and #5195 (23/12 and 30/12): keys
# and a live password readable in clear in the unified store. Same plan as the pass of #5195 (23/12):
# copy -> recount -> one transaction, UPDATE only, exact count or rollback -> recount.
# The values never leave the server and never appear on a command line: the fingerprint list holds names,
# lengths and SHA-256 only, the row list holds ids and column names only, candidates are cut and hashed by
# PostgreSQL.
#
# v2 (31/12/2026): the WINDOW port (step 6) replaces the forms alone as the candidate generator -- it finds
# a value wherever the whole value sits inside one token, like the coordinator's masker of 31/12 -- and the
# four tables are covered (roosync_attachments joins: its payload is masked as text and its size and sha256
# are recomputed, and the references that carry a size are updated).
#
# usage:
#   mask-by-fingerprint.sh --container NAME --db DB --admin-role ROLE --hash-file FILE --rows-file FILE \
#       --mode MODE [--exclude-name NAME]...
#     check                  read-only: counts by table, column and key name, by two readers (a READ ONLY
#                            transaction)
#     copy   --copy-dir DIR  preservation copy of the rows of the scope, every column, one CSV per table in DIR.
#                           The files hold the values: same rights as the backups, never overwritten.
#     load   --copy-dir DIR  the copy back into a database, for the rehearsal. Never on the production store.
#     apply  --expect M,R,D,A [--allow-production]
#                           one transaction, UPDATE only; nothing changes if the recount differs from
#                           M (messages), R (roosync_messages), D (roosync_dashboard_messages),
#                           A (roosync_attachments).
#     --rows-file  the read-only scanner's list (nc-where.json shape, or rows-<n>.json shape)
#     --expect     announced rows: the check run just before
#     --exclude-name  a key name to leave alone (a planted control, for instance)
#   The container named postgres_production refuses --mode apply without --allow-production, and --mode load
#   always. Rehearse on a throwaway container first.
#
# The hash file holds one line per value: "<name> <length> <sha256 hex>" (the length is the one of the
# reference masker: the length of the value, in characters).
#
# exit: 0 done (or checked); 1 usage or unreadable input; 2 refused; 3 the server refused (guard, cast, timeout).
#       On 3 nothing changed: the apply is one transaction. Output and errors carry counts, never a value.
set -euo pipefail
here="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
container='' db='' role='' hash_file='' rows_file='' mode='' expect='' copy_dir='' allow_prod=0
excludes=()
usage() { sed -n '2,33p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }
while [ $# -gt 0 ]; do
  case "$1" in
    --container) container="$2"; shift 2 ;;
    --db) db="$2"; shift 2 ;;
    --admin-role) role="$2"; shift 2 ;;
    --hash-file) hash_file="$2"; shift 2 ;;
    --rows-file) rows_file="$2"; shift 2 ;;
    --mode) mode="$2"; shift 2 ;;
    --expect) expect="$2"; shift 2 ;;
    --copy-dir) copy_dir="$2"; shift 2 ;;
    --exclude-name) excludes+=("$2"); shift 2 ;;
    --allow-production) allow_prod=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done
case "$mode" in check|copy|load|apply) ;; *) echo "missing argument" >&2; usage >&2; exit 1 ;; esac
if [ -z "$container" ] || [ -z "$db" ] || [ -z "$role" ] || [ -z "$hash_file" ] || [ -z "$rows_file" ]; then
  echo "missing argument" >&2; usage >&2; exit 1
fi
if [ ! -r "$hash_file" ] || [ ! -r "$rows_file" ]; then echo "unreadable input file" >&2; exit 1; fi
if [ "$mode" = apply ]; then
  case "$expect" in
    ''|*[!0-9,]*) echo "--mode apply needs --expect M,R,D,A (the numbers of the check run just before)" >&2; exit 1 ;;
  esac
fi
if { [ "$mode" = copy ] || [ "$mode" = load ]; } && { [ -z "$copy_dir" ] || [ ! -d "$copy_dir" ]; }; then
  echo "--mode $mode needs --copy-dir DIR, an existing directory" >&2; exit 1
fi
if [ "$mode" = apply ] && [ "$container" = postgres_production ] && [ "$allow_prod" -ne 1 ]; then
  echo "refused: $container is the production store; rehearse on a throwaway container first, then pass --allow-production" >&2
  exit 2
fi
if [ "$mode" = load ] && [ "$container" = postgres_production ]; then
  echo "refused: --mode load is for the rehearsal, never $container" >&2
  exit 2
fi
em=0 er=0 ed=0 ea=0
if [ -n "$expect" ]; then IFS=, read -r em er ed ea <<< "$expect"; fi

# The SQL parts are sent without any carriage return, whatever the line endings of the working copy.
part() { tr -d '\r' < "$here/$1"; }
fingerprints() {
  part mask-by-fingerprint-01-fp.sql
  awk 'NF { if (NF != 3 || $3 !~ /^[0-9a-fA-F]{64}$/ || $1 !~ /^[A-Za-z0-9_]+$/ || $2 !~ /^[0-9]+$/ || $2 + 0 < 12) { print "bad fingerprint line " NR " in the hash file" > "/dev/stderr"; bad = 1 } print $1 "\t" $2 "\t" $3 } END { exit bad }' "$hash_file"
  printf '\\.\n'
}
scope() {
  part mask-by-fingerprint-02-scope.sql
  printf '%s\n' "$scope_rows"
  printf '\\.\n'
}
psql() { docker exec -i "$container" psql -U "$role" -d "$db" -At -v ON_ERROR_STOP=1 "$@"; }
tables=(messages roosync_dashboard_messages roosync_messages roosync_attachments)
# the row id is a bigint for messages and roosync_dashboard_messages, text for the two others
key_of() { case "$1" in messages|roosync_dashboard_messages) echo 's.row_id::bigint' ;; *) echo 's.row_id' ;; esac; }

exclude_args=()
for name in ${excludes[@]+"${excludes[@]}"}; do exclude_args+=(--exclude-name "$name"); done
scope_rows="$(python -I "$here/rows_to_scope.py" "$rows_file" ${exclude_args[@]+"${exclude_args[@]}"})"
if [ -z "$scope_rows" ]; then echo "the list holds no row: nothing to do" >&2; exit 1; fi

case "$mode" in
  check)
    {
      fingerprints
      scope
      part mask-by-fingerprint-03-funcs.sql
      part mask-by-fingerprint-06-fw.sql
      part mask-by-fingerprint-04-check.sql
    } | psql
    ;;
  copy)
    for t in "${tables[@]}"; do
      if [ -e "$copy_dir/$t.csv" ]; then echo "refused: $copy_dir/$t.csv already exists (a preservation copy is never overwritten)" >&2; exit 2; fi
    done
    for t in "${tables[@]}"; do
      key="$(key_of "$t")"
      {
        # the scope is a session table (written before the transaction); the rows are read in a read-only one
        scope
        echo 'BEGIN READ ONLY;'
        printf '\\copy (SELECT * FROM %s WHERE id IN (SELECT %s FROM scope s WHERE s.table_name = %s) ORDER BY id) TO STDOUT WITH (FORMAT csv, HEADER)\n' "$t" "$key" "'$t'"
        echo 'COMMIT;'
      } | psql -q > "$copy_dir/$t.csv"
      echo "copied $t -> $copy_dir/$t.csv ($(wc -c < "$copy_dir/$t.csv") bytes)"
    done
    ;;
  load)
    for t in "${tables[@]}"; do
      if [ ! -r "$copy_dir/$t.csv" ]; then echo "unreadable $copy_dir/$t.csv" >&2; exit 1; fi
    done
    for t in "${tables[@]}"; do
      {
        # the rehearsal database holds the schema, not the other rows: no foreign key, no trigger during the load
        echo 'SET session_replication_role = replica;'
        scope
        printf '\\copy %s FROM STDIN WITH (FORMAT csv, HEADER MATCH)\n' "$t"
        cat "$copy_dir/$t.csv"
        printf '\\.\n'
        printf "SELECT 'loaded %s', count(*) FROM %s;\n" "$t" "$t"
      } | psql -q
    done
    ;;
  apply)
    {
      fingerprints
      scope
      part mask-by-fingerprint-03-funcs.sql
      part mask-by-fingerprint-06-fw.sql
      echo 'CREATE TEMP TABLE expect(m int, r int, d int, a int);'
      echo "INSERT INTO expect VALUES (${em}, ${er}, ${ed}, ${ea});"
      printf '\\echo counts-before\n'
      part mask-by-fingerprint-04-check.sql
      part mask-by-fingerprint-05-apply.sql
      printf '\\echo counts-after\n'
      part mask-by-fingerprint-04-check.sql
    } | psql
    ;;
esac
