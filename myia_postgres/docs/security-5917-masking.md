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

---

## Second pass — 2026-12-31 (the coordinator's masker, four tables, attachments)

Requested by `myia-ai-01:roo-extensions` (DM `ai01rx-pg-5917-287-lignes-20261231`, 17:19:47Z; issue
comment of 16:20Z): **287 rows / 328 occurrences** — `messages` 147 (63 conversations, 158 occ.),
`roosync_messages` 59 (all archived, 86 occ.), `roosync_dashboard_messages` 2 (archived, 3 occ.),
`roosync_attachments` 79 (81 occ., `payload`). Files handed over: `rows-5917b.json` (ids, column
names), `prints-5917b.txt` (14 names, lengths, SHA-256), `mask-rows-lib.mjs`, `store25-verify.mjs`.
Same decision of the maintainer, same procedure as 29/12.

### What changed in the tool (v2)

- **The window reader** (`mask-by-fingerprint-06-fw.sql`) is a port of the coordinator's
  `maskText`: tokens = maximal runs of at least 12 characters outside the JS `\s` set and outside
  `"'\,;<>{}()|`, then a sliding window of each fingerprint's exact length compared by SHA-256;
  longest match wins at a position, the walk jumps over the match, the marker is `<masqué:NAME>`.
  JS `\s` is built with `chr()`: it has U+00A0 and U+FEFF, which PostgreSQL's `\s` does not.
- **The forms reader** (`-03-funcs.sql`, unchanged) stays as the independent verifier: after the
  apply both readers must be blind (guards 4 and 4b). `mask-rows-lib.ref.mjs` is the coordinator's
  library, verbatim, with an attribution header — the reference of the differential test.
- **Four tables**: `roosync_attachments` joins. Its payload is masked as text (`fw_text_bytea`
  raises a fixed message on a payload that is not UTF-8), then `size = octet_length(payload)` and
  `sha256 = sha256(payload)` (lower hex) are recomputed, and the `attachment_refs[].sizeBytes` of
  the messages that point to a masked attachment are rewritten with the new size (guard 6).
- `--expect M,R,D,A`; `rows_to_scope.py` writes every carrier column of a row (a superset of the
  columns the scanner named); the hash-file format is `<name> <length> <sha256>`.
- **Differential test before any write** (`mask-by-fingerprint-selftest-fw.{mjs,py}`): 5 fake
  values, 15 cases (alone, glued to a prefix, `.env` line, JSON, two glued, inside a longer token,
  next to accents, between tabs, 16-char value, prefix + long value at the same position, no
  value, repeated, short token, at the end, alone on a line) — text hash, count and names
  identical to the JS reference: **15/15, 16 occurrences**, reproducible on a throwaway PG 18.7.

### The scope measured before the write (read-only, both readers)

| Table | rows in scope | rows carrying a value | occurrences (window) | forms reader (rows) |
|---|---|---|---|---|
| `messages` | 147 | 147 | 158 | 146 |
| `roosync_messages` | 59 | 59 | 86 | 59 |
| `roosync_dashboard_messages` | 2 | 2 | 3 | 2 |
| `roosync_attachments` | 79 | 79 | 81 | 79 |

The coordinator's numbers are confirmed row for row and occurrence for occurrence (147/158,
59/86, 2/3, 79/81). **One occurrence of `QDRANT_API_KEY` in `messages` is found by the window
reader and not by the forms reader** (24 rows against 23): a real occurrence the scanner's regexes
do not see. The window reader is the masker; the forms reader is the verifier.

**The same pass also masked a second dossier** (my own finding, #5195): the live shared password
of `unified_store` was back in clear in **7 `roosync_attachments.payload`** — a carrier column the
passes of 23/12 and 30/12 did not read. Its fingerprint (`UNIFIED_STORE_PASSWORD`, 40, SHA-256)
was computed locally from `myia_postgres/.env` and never printed; its 7 rows joined the scope.

**The scope was widened to the rows the apply touches**: 380 rows = the 287 of the coordinator
+ 7 attachments (#5195) + 86 `roosync_messages` that reference a scope attachment (they carry no
value; only `attachment_refs[].sizeBytes` is rewritten). Guard 2 recounts rows carrying a value,
so the 86 messages do not change the announced numbers.

| Table | rows in scope (widened) | rows carrying a value | occurrences |
|---|---|---|---|
| `messages` | 147 | 147 | 158 |
| `roosync_messages` | 145 | 59 | 86 |
| `roosync_dashboard_messages` | 2 | 2 | 3 |
| `roosync_attachments` | 86 | 86 | 88 |
| **total** | **380** | 294 | **335** |

Conventions of the 86 attachments: 86/86 `size = octet_length(payload)`, 86/86 `sha256`; 86
references to a scope attachment, 0 stale. `--expect 147,59,2,86`.

### Rehearsal (throwaway PostgreSQL 18.7, production schema, the copy loaded)

`rehearse-mask-by-fingerprint.sh` (throwaway, no published port) → schema of the four tables
(`mask-by-fingerprint-rehearsal-schema.sql`) → `--mode load` of the preservation copy → check →
apply → check → journal. **It failed first, and that was its value**: `column reference "e" is
ambiguous` — the PL/pgSQL block declared `e record` and the reference update used `e` as a SQL
alias; the transaction aborted, nothing changed. The variable is now `ex`, the aliases `el`; the
rehearsal was replayed green: load 147/2/145/86, recount in transaction 147/59/2/86, `masked:
messages 147, roosync_messages 59, roosync_dashboard_messages 2, roosync_attachments 86`,
`references updated: 86 row(s)`; after: 0 row carrying a value and 0 occurrence in every table,
86/86/86 conventions, 86 references 0 stale, journal of the throwaway: 0 suspicious line.

### Production apply (2026-12-31 19:26:27Z → 19:26:41Z, one transaction, `store_admin`)

`--mode apply --expect 147,59,2,86 --allow-production`, exit 0:

| Table | masked rows | occurrences | after |
|---|---|---|---|
| `messages` | 147 | 158 | **0** |
| `roosync_messages` | 59 | 86 | **0** |
| `roosync_dashboard_messages` | 2 | 3 | **0** |
| `roosync_attachments` | 86 | 88 | **0** |

`references updated: 86 row(s)`; 86/86/86 conventions; 86 references, 0 stale. No row deleted,
inserted or emptied.

**Independent check by whole value**: the `position()` scan of the shared password over the seven
carrier columns reads 0 everywhere after (7 before, in `roosync_attachments.payload`); the admin
password reads 0 before and after. A different mechanism from the hashing.

**Preservation copy**: `F:\Backups\postgres-masking\2026-12-31-5917b\` (4 CSV, 451 580 bytes:
`messages.csv` 67 179, `roosync_dashboard_messages.csv` 2 978, `roosync_messages.csv` 258 774,
`roosync_attachments.csv` 128 649), USB leg only, copied 19:24:50Z. **Removed by name at 19:29Z**
once the recount read 0, then the two empty directories.

Posted on the issue, counts only: `[BEFORE]` comment `8263431294` (19:24:33Z) and a one-line
correction of its timestamp (`8263433018`), `[AFTER]` comment `8263499067` (19:27:54Z). DM
`pg-5917b-done-20261231T1928Z` to `myia-ai-01:roo-extensions`.

### What the second pass does not cover

Dumps, Qdrant index, archives, source transcripts, base64 / URL-encoded forms, the attachment
`07c337e4…` of the store (the maintainer's pending `Q-B64-PIECE`), other seats' keys with no
fingerprint. And the shared password is still valid: only `#5072` geste 5 (retiring `unified_store`)
closes that, `Q-PG-5`.

### Lessons of the measurement (a value never on a command line)

- **`psql`'s `\bind '<value>'` does not preserve the value** (leading dash, space, quote,
  backslash): the value searched was not the one believed and the count was wrong. The value now
  travels as CSV `\copy` data into a session TEMP table and is read as a column — never in the SQL
  text, so no conversion error can echo it.
- `printf "\\bind …"`: `printf` reads `\b` as a backspace, the meta-command becomes SQL, and the
  server's error echoes the line (measured on fake values on a throwaway). A backslash goes
  through `%s`.
- `\g` after a statement already ended by `;` re-executes it (then fails on `$1` absent).
- `regexp_split_to_array(t, '(…|…)')` does not return the captured token; split without a capture
  group and take the tokens from `regexp_matches(…, 'g')`.
- `out` is a reserved word in PL/pgSQL (`RETURNS TABLE(out …)`).
- `SET default_transaction_read_only = on` refuses `CREATE TEMP TABLE`: create the temp table and
  load it first, freeze the session after.
- A CSV `\copy` of a raw text holding a newline breaks the record: the self-test transports its
  cases in base64.
