# #5195 volet 2 — masking the stored credential rows (2026-12-23)

Requested by `myia-ai-01:roo-extensions` (message `ai01-rx-postgres-5195-20261223`,
23/12 01:20Z) and handed over on the issue (jsboige/roo-extensions#5195, comment
[HANDOFF] 23/12 00:20:39Z, then `[RELEASED]` by the user same minute). User decision
relayed (06/12): mask, no deletion, no encryption, no key rotation without a public
leak. Plan applied: copy → one transaction with a count guard → probe → remove copy.

## What was measured before (counts only, no value, no hash, no content)

Probe `node scripts/pg/probe-store-credential-rows.mjs` (roo-extensions, `d4477389`)
at 2026-12-23 02:36:50Z and 02:42:26Z — identical:

| Measure | Value |
|---|---|
| rows `ILIKE '%UNIFIED_STORE_PG_URL=postgres://%'` | 90 |
| rows carrying the form `UNIFIED_STORE_PG_URL=postgres://<user>:<password>@…` | 69 in 58 conversations (17/08 11:14Z → 14/11 12:25Z) |
| rows carrying the LIVE credential | 48 in 44 conversations |
| other rows (no live occurrence) | 21 in 18 conversations, 8 distinct values — of which 16 occurrences are already `user:***@` (masked with `***`) |
| distinct values over all occurrences | 9 |

Forms never measured before (this pass, counts and character-shape fingerprints only):

- **`postgresql://`** — 2 rows (`UNIFIED_STORE_PG_URL=postgresql://…`): the same
  documentation example in two conversations (`…@host:5…` placeholder), not live.
  **Not masked** (example).
- **JSON form** (`"UNIFIED_STORE_PG_URL": "…"`): **0 row**.
- **`tool_calls` column**: 1 row, 2 occurrences of a `user:pass`-like placeholder, not live — **not masked**.
- **URL without the variable name** (`postgres(ql)?://<user>:<password>@…`, content
  only): 118 occurrences in 116 rows, 11 distinct values. Among them:
  - **3 rows carry the LIVE credential** (ids 6373458050, 6374345543, 6378529588) — masked in the same transaction (the live value must not stay readable under another spelling);
  - 72 + 1 occurrences already masked (`user:***@`, `***:***@`);
  - 19 `user:pass`-like and 21 `a:a`-like placeholders;
  - 4 documentation examples inspected with the URL masked in the output (`ece_db`, `pauwels_db`, `db.internal:5433/unified_store`, `db.example.invalid/store`) — **not masked**.

## Preservation copy

Rows to change (69 form rows + the 3 unnamed live rows = 72), columns
`id, task_id, message_id, seq, role, ts, content, tool_calls`, exported as CSV to
`F:\Backups\postgres-backups\_5195-credential-rows-20261223\messages-rows.csv`
(30 960 bytes, 72 rows + header, same inherited rights as the backup root, USB leg —
never GDrive). Removed once the probe after exited 0 (directory removed too).

## Rehearsal (throwaway PG 18.7 `pg-reh-5195`, removed after — script `.tmp/obs-20261223/rehearse-5195.sh`)

- Loaded the 72 rows; the predicate matched **69** form rows (probe number).
- **Failure path** (guard set to 68): exception, rollback, nothing changed.
- **Good path**: `named form expected=69 updated=69`; `unnamed live expected=3 updated=3`;
  after: 69 rows `UNIFIED_STORE_PG_URL=postgres://***:***@`, 0 clear credential left
  in the 72 rows.
- **Second pass**: same counts (69/69, 3/3), values unchanged (idempotent).
- `unified_store` still reads the table (72 rows).

## Production apply (2026-12-23 02:43:18Z, one transaction, `store_admin`)

```sql
BEGIN;
SET LOCAL statement_timeout = '120s';
DO $$
DECLARE expected bigint; updated bigint;
BEGIN
  SELECT count(*) INTO expected FROM messages WHERE content ~* 'UNIFIED_STORE_PG_URL=postgres://[^/@[:space:]''"\\]+:[^/@[:space:]''"\\]+@';
  IF expected <> 69 THEN RAISE EXCEPTION '5195 guard: probe announced 69 form rows, read %', expected; END IF;
  UPDATE messages SET content = regexp_replace(content, '(UNIFIED_STORE_PG_URL=postgres://)[^/@[:space:]''"\\]+:[^/@[:space:]''"\\]+@', '\1***:***@', 'gi')
   WHERE content ~* 'UNIFIED_STORE_PG_URL=postgres://[^/@[:space:]''"\\]+:[^/@[:space:]''"\\]+@';
  GET DIAGNOSTICS updated = ROW_COUNT;
  IF updated <> expected THEN RAISE EXCEPTION '5195 count mismatch named: expected=% updated=%', expected, updated; END IF;
  SELECT count(*) INTO expected FROM messages WHERE id IN (6373458050,6374345543,6378529588);
  UPDATE messages SET content = regexp_replace(content, '(postgres(ql)?://)[^/@[:space:]''"\\]+:[^/@[:space:]''"\\]+@', '\1***:***@', 'gi')
   WHERE id IN (6373458050,6374345543,6378529588);
  GET DIAGNOSTICS updated = ROW_COUNT;
  IF updated <> expected THEN RAISE EXCEPTION '5195 count mismatch unnamed: expected=% updated=%', expected, updated; END IF;
END $$;
COMMIT;
```

Output: `5195 named form: expected=69 updated=69`, `5195 unnamed live: expected=3 updated=3`,
COMMIT. Only `content` changed; `id`, `task_id`, `seq`, `ts`, `role`, `tool_calls`
untouched. Fixed mask: `***:***` (user and password hidden; the scheme and host stay).

## Verification after (2026-12-23 02:43:28Z)

- Probe again: **exit 0**, `69` form rows (58 conversations), **0 row with the live
  credential** ("TENU pour cette forme uniquement"), distinct values over the form
  occurrences = 1 (the mask).
- SQL: `named_masked=69`, clear credential left in the form = 0, clear left in the 3
  unnamed rows = 0, `unnamed_live_masked=3`.
- Container `Up (healthy)`; server log since 02:42:20Z: only SSL EOF noise from client
  readers, no error from the transaction.

## What remains (not touched, no GO)

- The **dumps of the last 30 days** (and the 4 Mondays kept) and the USB/GDrive legs
  still hold the pre-mask rows in clear — retention policy unchanged on purpose
  (deleting dumps needs a user GO). They age out by themselves.
- The **semantic index (Qdrant)** is a separate store; masking `messages` does not
  change it.
- The 2 `postgresql://` example rows, the `tool_calls` placeholder, the unnamed
  `user:pass`-like placeholders (`u:p`, `user:pass`) and the 4 documentation examples
  stay as they are (measured not live).

Rollback: restore the CSV from the preservation copy (deleted after step 4) — or
re-ingest the conversations from their sources (the store is a derived index).
