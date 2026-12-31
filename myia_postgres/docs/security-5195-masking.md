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

---

## Second pass (2026-12-30 19:00Z–19:21Z) — the credential was LIVE again

`myia-ai-01:roo-extensions` asked on 30/12 11:26Z to re-run the probe and, on 0,
tick the boxes and close #5195. The probe returned **0 for its own single shape**
(`UNIFIED_STORE_PG_URL=postgres://<user>:<password>@`). That verdict was **true and
insufficient**: the probe measures one spelling only (its own docstring says so).

A wider measurement — search on the **whole value**, not on the URL form — found
**16 rows of the store carrying the still-valid `unified_store` password**:

| Column | Rows |
|---|---|
| `messages.content` | 10 |
| `messages.tool_calls` | 5 |
| `roosync_messages.body` | 1 |

Oldest 03/09, newest 03/12 16:21Z.

## Proof of life (the part that decides)

A value written in clear is only a *risk*; a value that still **authenticates** is a
*live credential*. Proof, done inside the container, value never leaving it:

- read the candidate `(user, password)` pairs out of the store itself;
- authenticate them **over TCP to the container's own IP** (172.17.0.5:5432), where
  `pg_hba` requires `scram-sha-256`;
- **never over the local socket** — `local` / `127.0.0.1` / `::1` are `trust` in
  `pg_hba`, so a loopback test passes **without checking any password** (false
  positive). The oracle was validated first with a deliberately wrong password,
  which must be rejected;
- the password never appears in a command line, a file, or a session output.

Result: 11 candidate pairs, **1 authenticates** as `unified_store`. The credential
was live.

## Masking (protocol of 23/12, same guards)

Preservation copy to the **USB leg only** (15 `messages` rows + 1 `roosync_messages`
row), then **one transaction** with count guards:

- `UPDATE messages SET content = replace(content, p, '***')` → 10 rows;
- `UPDATE messages SET tool_calls = replace(tool_calls::text, p, '***')::jsonb` → 5 rows;
- `UPDATE roosync_messages SET body = replace(body, p, '***')` → 1 row;
- guard: total rows carrying the value must be **16** before, **0** after, recounted
  **inside the same transaction**; any mismatch → rollback.

Output: `masked: content=10 tool_calls=5 body=1 (total before=16, after=0)`, COMMIT.
The `tool_calls` replacement keeps valid JSON (`replace(...::text)::jsonb`).

## Independent re-verification

- whole-value search over the 4 columns → **0 row** carries the value;
- liveness re-test → **0 live** pair of 10 candidates;
- the repo probe → 0 for its shape;
- the 16 rows are **intact** (nothing deleted, only the value replaced);
- container temp files and the USB copy removed after verification.

## Why the password is still valid

Masking a store does not invalidate anything: the password of the `unified_store`
role is unchanged. **Retiring that shared role (#5072, geste 5) is what closes the
exposure** — 7 seats still authenticate with it. This is the subject of the registry
question `Q-PG-5` on the `global` dashboard.

## Residues, said as they are

- the **dumps** (including the one of 30/12) hold the pre-mask rows in clear;
- the **Qdrant index** and the local session skeletons are separate stores;
- the **credential itself remains valid** until the role is retired.

Rollback of this pass: restore from the USB preservation copy (deleted after
verification) or re-ingest from the conversation sources.

## Widening the probe — what the repo probe does not see (2026-12-31)

`myia-ai-01:roo-extensions` keeps the probe (`scripts/pg/probe-store-credential-rows.mjs`
in roo-extensions) and asked on 30/12 21:53Z for the shapes it is blind to. This
section is the hand-off: what was measured, which columns, and the two rules that
turned a "0" into 16 rows. The probe itself stays in its owner's repo.

### The scope rule — count rows carrying the WHOLE value

A shape-based count is a lower bound. On 30/12 the URL-form count was 5 rows; the
whole-value count on the same candidates was **16**. Once a candidate pair
`(user, password)` is extracted, the row count that matters is the one that
searches the password as a whole string, whatever the spelling around it:

```sql
-- value passed as a bind parameter ($1) — never inlined, never printed
SELECT 'content'          AS col, count(*) FROM messages                   WHERE position($1 in content) > 0
UNION ALL SELECT 'tool_calls',        count(*) FROM messages               WHERE position($1 in tool_calls::text) > 0
UNION ALL SELECT 'roosync_body',      count(*) FROM roosync_messages       WHERE position($1 in body) > 0
UNION ALL SELECT 'dashboard_content', count(*) FROM roosync_dashboard_messages WHERE position($1 in content) > 0;
```

Four columns, all read by every seat: **no shape-based probe can claim more than
"0 for this shape"**.

### The three shapes the probe was blind to

Named by the probe's owner on 30/12 21:53Z. What was measured on the pass:

| Scope | Rows on 30/12 |
|---|---|
| URL form **with** the variable name — the probe's own shape | 0 |
| URL form (`postgres://` / `postgresql://`), with or without the variable name | 5 |
| **whole value**, whatever the spelling around it | **16** (10 `content`, 5 `tool_calls`, 1 `roosync_messages.body`) |

So 11 rows carried the value outside any URL form. **Not measured**: how those
11 split between a `PASSWORD=` assignment line and other spellings — the pass
counted by column, not by shape. The `tool_calls` column alone held 5 rows: a
probe that reads `messages.content` only cannot see them.

Form of the candidate extraction (rewritten from the notes of the pass — the
scratch files were deleted after the gesture; **re-rehearse on a throwaway
container before reuse**). Values are replaced by a fingerprint before they
leave the server:

```sql
SELECT left(md5(u), 12) AS fingerprint, count(*) AS occurrences
FROM (
  SELECT (regexp_matches(content, 'postgres(?:ql)?://([^@[:space:]"'']+)@', 'g'))[1] AS u FROM messages WHERE content ~ 'postgres(?:ql)?://[^@[:space:]"'']+@'
  UNION ALL
  SELECT (regexp_matches(tool_calls::text, 'postgres(?:ql)?://([^@[:space:]"'']+)@', 'g'))[1] FROM messages WHERE tool_calls::text ~ 'postgres(?:ql)?://[^@[:space:]"'']+@'
  UNION ALL
  SELECT (regexp_matches(body, 'postgres(?:ql)?://([^@[:space:]"'']+)@', 'g'))[1] FROM roosync_messages WHERE body ~ 'postgres(?:ql)?://[^@[:space:]"'']+@'
  UNION ALL
  SELECT (regexp_matches(content, 'postgres(?:ql)?://([^@[:space:]"'']+)@', 'g'))[1] FROM roosync_dashboard_messages WHERE content ~ 'postgres(?:ql)?://[^@[:space:]"'']+@'
) c GROUP BY fingerprint ORDER BY occurrences DESC;
```

Traps met on 30/12 while writing it: PostgreSQL returns the **first capture
group** of `substring(text from pattern)` — write `(?:ql)?` for a non-capturing
group, or the result is `ql`; a `UNION` needs every branch cast to the same type
(`id::text`); `md5()` is built in, `digest()` needs pgcrypto.

### The liveness test — a clear value is a risk, an authenticating value is a credential

The decisive measurement is not "the value is written somewhere" but "the value
still opens the door". Test each candidate pair by authenticating with it:

- **never through the local socket or loopback** — `local`, `127.0.0.1` and `::1`
  are `trust` in `pg_hba`, so a loopback attempt passes **without any password
  being checked** (false positive);
- over TCP on a `scram-sha-256` path: from inside the container, the container's
  own IP; from a seat, the ordinary published port is already such a path;
- validate the oracle first with a deliberately wrong password, which **must**
  be rejected, and expect two `FATAL: password authentication failed` lines per
  refused attempt with `sslmode=prefer` (TLS attempt, then plaintext fallback);
- the value goes from the store to the connection attempt in process memory
  only: no command line, no file, no output — print counts.

On 30/12: 11 candidate pairs, 1 authenticated as `unified_store`; after the
masking pass, 0 of 10.

### What a widened probe still will not see

The dumps (30 days + Mondays), the Qdrant index, the local session skeletons —
separate stores, listed as they are in the section above.

## Third pass — 2026-12-31 19:26Z (the shared password was back, in 7 attachment payloads)

The widened probe of 31/12 (seven carrier columns, whole-value `position()` of the live password,
read-only, the value carried as CSV `\copy` data into a session TEMP table, never in the SQL text)
found the **live shared `unified_store` password in 7 `roosync_attachments.payload`** — a carrier
column the passes of 23/12 and 30/12 did not read (they covered four columns: `messages.content`,
`messages.tool_calls`, `roosync_messages.body`, `roosync_dashboard_messages.content`). The six
other columns read 0; the admin password (`store_admin`) read 0 everywhere, before and after.

Masked in the **same transaction** as the #5917 second pass (2026-12-31 19:26:27Z → 19:26:41Z,
one transaction, UPDATE only, exact count or ROLLBACK): 86 attachments masked in all (79 of #5917
+ these 7), `size` and `sha256` recomputed on each, the 7 referencing messages'
`attachment_refs[].sizeBytes` rewritten with the new size; after: whole-value scan 0 in all seven
columns. The 7 rows are intact — the value became `<masqué:UNIFIED_STORE_PASSWORD>`, no row was
deleted.

The fingerprint (`UNIFIED_STORE_PASSWORD`, length 40, SHA-256) was computed locally from
`myia_postgres/.env` and never printed; the tool compares only names, lengths and hashes (the
candidates are cut and hashed inside the server). Rehearsed on a throwaway PG 18.7 before the
write, with the same files; the copy of preservation on the USB leg was removed by name after the
recount. Dossier and guards: `security-5917-masking.md`, "Second pass — 2026-12-31".

The password is still valid: masking the store does not change it. `#5072` geste 5 (retiring the
shared role) is what closes the exposure — `Q-PG-5` on the `global` dashboard, due 02/01.
