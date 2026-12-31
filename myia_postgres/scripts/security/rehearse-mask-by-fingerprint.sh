#!/usr/bin/env bash
# rehearse-mask-by-fingerprint.sh - the rehearsal of a masking pass, on a throwaway PostgreSQL 18.7.
#
# What it proves, before anything is written in the production store:
#   1. the preservation copy loads back into a database that carries the production columns;
#   2. the check (read-only) sees the same rows and the same occurrences as the production check;
#   3. the apply (one transaction, UPDATE only) passes its guards: the recount equals the announced
#      numbers, each UPDATE touches its recounted rows, and the two readers are blind afterwards;
#   4. the attachments keep their conventions and the references carry the new size.
#
# What it does NOT prove: anything about the production volume, the production locks or the production
# plan. The production apply is a separate run, with the same files.
#
# usage: NAME=<conteneur> COPY_DIR=<dossier de preservation> HASH_FILE=<empreintes> ROWS_FILE=<liste> \
#            EXPECT=<M,R,D,A> bash rehearse-mask-by-fingerprint.sh
set -euo pipefail
here="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"
NAME="${NAME:-pg-reh-mask}"
COPY_DIR="${COPY_DIR:?the preservation copy is needed}"
HASH_FILE="${HASH_FILE:?the fingerprint list is needed}"
ROWS_FILE="${ROWS_FILE:?the row list is needed}"
EXPECT="${EXPECT:?the announced numbers are needed}"
DB=rehearsal
OUT="${OUT:-.tmp/rehearse-mask-$(date -u +%Y%m%d-%H%M%S).out}"

echo "=== rehearsal on $NAME (throwaway, no published port)" | tee -a "$OUT"
docker run -d --rm --name "$NAME" -e POSTGRES_PASSWORD=throwaway-not-a-secret postgres:18-trixie >/dev/null
for i in $(seq 1 45); do
  if docker exec "$NAME" pg_isready -U postgres -q 2>/dev/null; then break; fi
  sleep 2
done
docker exec -i "$NAME" psql -U postgres -d postgres -X -q -v ON_ERROR_STOP=1 -c 'CREATE DATABASE rehearsal;' >/dev/null
docker exec -i "$NAME" psql -U postgres -d "$DB" -X -q -v ON_ERROR_STOP=1 < "$here/mask-by-fingerprint-rehearsal-schema.sql" >> "$OUT" 2>&1

echo "=== load the preservation copy" | tee -a "$OUT"
bash "$here/mask-by-fingerprint.sh" --container "$NAME" --db "$DB" --admin-role postgres \
  --hash-file "$HASH_FILE" --rows-file "$ROWS_FILE" --mode load --copy-dir "$COPY_DIR" >> "$OUT" 2>&1

echo "=== check (read-only)" | tee -a "$OUT"
bash "$here/mask-by-fingerprint.sh" --container "$NAME" --db "$DB" --admin-role postgres \
  --hash-file "$HASH_FILE" --rows-file "$ROWS_FILE" --mode check >> "$OUT" 2>&1

echo "=== apply (one transaction, UPDATE only)" | tee -a "$OUT"
bash "$here/mask-by-fingerprint.sh" --container "$NAME" --db "$DB" --admin-role postgres \
  --hash-file "$HASH_FILE" --rows-file "$ROWS_FILE" --mode apply --expect "$EXPECT" >> "$OUT" 2>&1

echo "=== check after (0 row with a key expected)" | tee -a "$OUT"
bash "$here/mask-by-fingerprint.sh" --container "$NAME" --db "$DB" --admin-role postgres \
  --hash-file "$HASH_FILE" --rows-file "$ROWS_FILE" --mode check >> "$OUT" 2>&1

echo "=== the journal of the throwaway (a value must never appear there)" | tee -a "$OUT"
docker logs "$NAME" 2>&1 | grep -c -iE 'masqué|sk-|api[_-]?key|bearer|secret|password' | sed 's/^/lignes suspectes : /' | tee -a "$OUT" || true

docker stop "$NAME" >/dev/null
echo "=== throwaway stopped, removed (--rm)" | tee -a "$OUT"
echo "rehearsal log: $OUT"
