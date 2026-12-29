# #5917 — masking the rows that carry NanoClaw's keys (2026-12-29)

Requested by `myia-ai-01:roo-extensions` (message `ai01-postgres-5917-20261229`; comments
[MEASURE] 29/12 10:47Z and 11:28Z on jsboige/roo-extensions#5917). User decision (28/12,
Q-SECRETS, quoted in the body of the issue): no public leak, so no key renewal — **the values are
masked in the conversations**. Same plan as #5195 on 23/12: copy → recount → one transaction with
a count guard → recount → remove the copy. Posted on the issue, counts only: `[BEFORE]`
(comment `8190104766`, 15:15Z) and `[AFTER]`.

## What was measured before (counts only, no value, no hash, no content)

| Measure | Value |
|---|---|
| Reference scan of the coordinator, 10:47Z | 155 rows: `messages` 125 (72 conversations, 8 machines), `roosync_messages` 29 (all archived), `roosync_dashboard_messages` 1 |
| Recounts with the same patterns and fingerprints, 14:19Z and 15:05Z | 155 rows, **the same 155 rows and the same columns** as the 10:47Z list |
| Control (rows read, all three tables) | 198 684 / 110 724 / 17 483 464 |
| Occurrences to mask | **176**: 129 in `content` + 6 in `tool_calls` of `messages`, 38 in the `body` of `roosync_messages`, 3 in the dashboard row |
| Columns by table | `messages`: 119 `content`, 6 `tool_calls`; `roosync_messages`: 29 `body`; `roosync_dashboard_messages`: 1 `content` |
| Markers already present before the pass | 0 |

By key name (rows):

| Name | `messages` | `roosync_messages` | dashboard |
|---|---|---|---|
| `LOCAL_MEDIUM_API_KEY` | 59 | 24 | 1 |
| `PROXY_HEADER_KEY` | 32 | — | — |
| `MCP_PROXY_BEARER` | 14 | 2 | — |
| `ASR_API_KEY` | 12 | 3 | — |
| `GH_TOKEN_CLUSTERMANAGER` | 4 | — | — |
| `LOCAL_MINI_API_KEY` | 4 | 8 | 1 |
| `GH_TOKEN` | 1 | — | — |
| `GH_TOKEN_EPITA` | 1 | — | — |

The reference pass reads the text and JSON columns of seven tables. The columns it does not read
(`conversations`: title, metadata and the five other text columns, 18 888 rows; `harmonization_*`;
`roosync_store_meta`) were counted with the same patterns before the pass: **0 row**.

## The tool: `scripts/security/mask-by-fingerprint.sh`

`check` (read-only counts), `copy` (preservation copy of the scope), `load` (the copy into a
rehearsal database, never the production store), `apply` (one transaction, UPDATE only). The SQL
is in `mask-by-fingerprint-01..05.sql`, the scanner's list is turned into a scope by
`rows_to_scope.py` (ids and column names only).

- **Nothing to mask leaves the server.** The inputs are names, SHA-256, row ids and column names.
  The candidates are cut and hashed by PostgreSQL (`pg_temp` functions, gone with the session);
  a value is compared with the fingerprints inside the server and replaced in place.
- **Guards of `apply`** (an exception aborts the transaction, psql stops, nothing is changed):
  every row of the scope still exists; the recount made inside the transaction equals the
  announced numbers; each UPDATE touches exactly its recounted number of rows; afterwards the
  scanner's forms find nothing left in the scope.
- **Production is refused** without `--allow-production` (`apply`) and always (`load`).
- Output and errors carry counts only. An invalid masked `tool_calls` would raise a message
  without detail (`fp_mask_jsonb`).

### The port is the scanner's, and it was tested against it

The masking functions run the four candidate patterns of the reference scanner
(`roo-extensions .tmp/c41/nc-where.mjs`) and look the candidates up by SHA-256. A differential
test (`scripts/security/mask-by-fingerprint-selftest.sh`, fake values only, reproducible) compares
the server with the scanner's engine on 3 066 strings, 3 000 of them drawn at random: **no
difference** (the strings that carry a value carry the same names on both sides; the others are
blind on both sides), and after the SQL mask neither the server nor the scanner's patterns find
anything. The test caught two defects before the pass:

- `\s` is not the same set in JavaScript and in the server (the server's has no U+00A0, no
  U+FEFF): a value followed by a no-break space was seen by the scanner and not by the first
  port. The set is now written in full in `mask-by-fingerprint-03-funcs.sql`.
- Two values glued together make a single candidate: the second one is invisible as long as the
  first stands, and shows once it is replaced. A single pass left it. `fp_mask` now applies the
  list again until nothing is found (longest candidates first).

Two faults of transcription were also caught by reading the reference line by line: the body of
the first pattern is lower-case hex only, and the lane's copy of the scanner had to be aligned on
it before being trusted for a recount.

## Preservation copy

The 155 rows, every column, one CSV per table, to
`F:\Backups\postgres-backups\_5917-credential-rows-20261229\` (110 772 bytes: `messages.csv`
58 504, `roosync_messages.csv` 50 979, `roosync_dashboard_messages.csv` 1 289), 15:12:14Z.
USB leg only, never GDrive, rights inherited from the backup root. Checked on the host: 125 / 29
/ 1 records, headers equal to the tables' columns, ids equal to the scope; and the scanner's own
patterns, run on the copy, find exactly the 155 rows and the 166 (row, column, name) of the list.
**Removed by name at 15:22Z, once the recount read 0**, then the directory itself; the rehearsal
database and its volume were removed too.

## Rehearsal (throwaway PostgreSQL 18.7 `pg-reh-5917`, schema of the store, the copy loaded)

- Control before: the counts of the production (125 / 29 / 1, 129 + 6 / 38 / 3 occurrences).
- Per-row fingerprints (md5 of each text column, names) of the 155 rows: **identical** between
  the production store and the rehearsal database — the copy is the scope.
- **Failure path** (announced 124,29,1): `guard 2: announced (124, 29, 1), read (125, 29, 1) -
  nothing changed`, exit 3, the rows are the same.
- **Good path** (announced 125,29,1): exit 0, 3 s, `masked: messages 125 row(s),
  roosync_messages 29 row(s), roosync_dashboard_messages 1 row(s)`; after: 0 row with a value,
  0 occurrence, 129 / 6 / 38 / 3 markers — the number of occurrences before.
- **Second pass**: the same announced numbers are refused (the recount reads 0), nothing
  changes; `0,0,0` changes nothing.
- `tool_calls` (6 rows): valid JSON, same shape, one leaf changed in each.
- The scanner's patterns over the masked rows (280 texts): **0 row with a value**.
- The seat role `unified_store` reads the three tables.

## Production apply (2026-12-29 15:15:21Z, one transaction, `store_admin`)

`mask-by-fingerprint.sh --mode apply --expect 125,29,1 --allow-production`, exit 0, 2 s:

```text
recount in transaction: messages 125, roosync_messages 29, roosync_dashboard_messages 1
masked: messages 125 row(s), roosync_messages 29 row(s), roosync_dashboard_messages 1 row(s)
```

| Table | Rows with a value before → after | Occurrences before → after | Markers after |
|---|---|---|---|
| `messages` | 125 → **0** | 129 + 6 → **0** | 129 + 6 |
| `roosync_messages` | 29 → **0** | 38 → **0** | 38 |
| `roosync_dashboard_messages` | 1 → **0** | 3 → **0** | 3 |

Only `content`, `tool_calls` and `body` changed. Each value became `<masqué:NAME>`. The masked
rows of the production were compared with the copy as in the rehearsal: same result (6 rows
`tool_calls`, 119 contents changed, 129 markers, 0 problem). Server log since 15:00Z: no error
from the transaction.

## Verification after

Independent recount of the whole store, 15:15:30Z → 15:20:50Z, the scanner's own patterns and
fingerprints, planted control found:

| Table | Rows read | Rows with a value |
|---|---|---|
| `roosync_dashboard_messages` | 198 709 | **0** |
| `roosync_messages` | 110 741 | **0** |
| `messages` | 17 486 006 | **0** |

The list it produced is empty (`[]`). The control the scanner plants was found, so the instrument
worked: 0 is a measure, not a silence.

A count by the marker string (`LIKE '%<masqué:%'`) reads 124 rows in `messages`, 31 in
`roosync_messages` and 2 in the dashboard: 8 of them are outside the scope, and they are messages
that *talk about* the marker (this lane's own request and reply, a dashboard post, and
conversations of other seats). That count is a heuristic; the recount by fingerprint above is the
measure.

Posted on the issue, counts only: `[BEFORE]` comment `8190104766` (15:15Z), `[AFTER]` comment
`8190297165` (15:21Z).

## What remains (not touched, no GO)

- The **dumps** of the last 30 days and the Mondays kept, on their three legs, still hold the
  155 rows as they were before 15:15Z. Deleting a dump needs a user GO; they age out.
- The **Qdrant index** is another store: masking `messages` here does not change it.
- The **source transcripts** of the 72 conversations are each machine's; the coordinator sends
  each lane its list once the store reads 0.
- The archives and the mirrors are not measured here.

## What this pass cannot mask

The masking sees what the scanner sees, by construction. Left as they are, and not counted: a
value glued to other token characters (`prefix-<value>`, two values written side by side), a
value longer than 200 characters after a key word, a hex value written in upper case inside a
longer token, a value after a word that is not one of the scanner's key words. Measured on fake
values in the differential test; not measured on the store.

## Incidents of this pass

Two ERROR lines written in the production server log by this lane, before the gesture, no value
in either: 15:06:08Z `missing data for column "h"` (a hand-built batch fed the fingerprint file
with its spaces instead of tabs) and 15:11:37Z `cannot execute CREATE TABLE in a read-only
transaction` (the first `copy` mode opened its read-only transaction before creating the scope
table; fixed, and the mode was tried on the throwaway first). Lesson: a new SQL path goes to the
throwaway database before the production store, whatever its mode.

## Rollback

While the copy exists: reload its three CSVs (`--mode load` on a throwaway, then update the
production rows from it) — or re-ingest the conversations from their sources: the store is a
derived index.
