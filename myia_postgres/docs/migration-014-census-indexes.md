# Migration 014 — the two census indexes (applied 2026-12-15)

Status: **applied in production on 2026-12-15**, 19:38:16Z → 19:38:20Z (`store_admin`, local
socket, one statement at a time, outside any transaction block). No session cut, no line modified,
no seat to reconfigure. Rollback: below — **the order matters**.

Source: roo-state-manager migration `servers/roo-state-manager/migrations/014_roosync_dashboard_census_indexes.sql`,
PR jsboige-mcp-servers#2210 (merged 2026-12-15 15:30:14Z, `3f496eff4`), issue roo-extensions#5382
(the dashboard census by key cost a walk of every archived row of the key: 473 ms on
`workspace-CoursIA` on 2026-12-13, four reads past their 2.5 s bound).

## What the store now holds

- `roosync_dashboard_tags_lower(jsonb)` — `LANGUAGE sql IMMUTABLE PARALLEL SAFE`, owner
  `store_admin`, default ACL (EXECUTE to PUBLIC), so the seats' role `unified_store` can call it.
  The reader's index-served predicate calls the function by name: without EXECUTE every census of a
  host carrying the new code would fail with `permission denied`. Nothing had to be granted.
- `idx_roosync_dash_msgs_tags_lower` — GIN over `roosync_dashboard_tags_lower(tags)`, partial
  (`WHERE archived_at IS NOT NULL`), 648 kB.
- `idx_roosync_dash_msgs_leading_token` — B-tree over the lowercased leading `[TAG]` token of the
  body, same predicate, 1 680 kB.

A reader emits the index-served predicate **only when PostgreSQL reports both indexes valid**, and
only once its host runs the code of ms#2210 (bump of `mcps/internal` in roo-extensions). A host
without them keeps the predicate of before, word for word.

## Why this lane applied it, and what was read first

Applying the client's migrations with the administration account is the documented procedure
(`README.md`; CLAUDE.md: `store_admin` = migrations). The coordinator review on ms#2210
(`myia-ai-01`, APPROVED, 14:36:58Z) says the migration "must be applied by the owner of the live
store". The request came as a HIGH direct message from `myia-po-2024:roo-extensions`
(`po2024-ai01postgres-1810-ms2210-migration014`), relaying `ai-01:roo-extensions`.

Read before any gesture: the PR (state MERGED, one review APPROVED, no `CHANGES_REQUESTED`, no
inline comment, no other comment than the author's bench annex), the issue (body and comments),
and the migration file at the commit. The SQL of the request is a literal copy of lines 79–95 of
the file (sha256 `40af6213…e9ae37b8` at `3f496eff4`), comment prefix removed.

Shapes of the live data, read-only before the rehearsal (the PR had only run on a synthetic corpus):
`tags` is a JSON array of strings on every row (168 882 / 168 882, at most 8 elements); `content`
is never NULL; the leading token is at most 1 972 bytes (a B-tree entry is limited to about
2 704); 159 036 archived rows out of 168 882. Nothing there to make a build fail.

## Rehearsal — throwaway container, removed afterwards

`pg-reh-m014`: same image as production (`postgres:18-trixie`, 18.7), same settings
(`shared_buffers` 1 GB, `maintenance_work_mem` 256 MB, collation `en_US.utf8`), the production
schema and a `pg_dump` copy of `roosync_dashboard_messages` and its parent `roosync_dashboards`
(168 883 rows, `workspace-CoursIA` = 33 165 archived). The block was taken from the file, not
retyped. Measured:

| Check | Result |
|---|---|
| Block applied as written | 21 ms (function) + 1 159 ms (GIN) + 2 191 ms (B-tree) + 1 341 ms (`ANALYZE`); both indexes `indisvalid = t` |
| Second run of the block | idempotent: two `NOTICE … already exists, skipping`, exit 0, both valid |
| `EXECUTE` for `unified_store` | true (default ACL) |
| Same rows, same order | 521 rows, fingerprint of the ordered ids identical in both predicate forms |
| Census on `workspace-CoursIA`, warm | 352–780 ms → 16–31 ms; ~39 500 buffers → 779 |
| Cold = first statement after a cluster restart (OS page cache **not** cold), each form first in its own run | before: 1 244 ms and 626 ms; after: 69 ms and 20 ms |
| Writes during a build | 419 auto-committed inserts by the seats' role across a 1.5 s `CONCURRENTLY` build; median gap 54.6 ms, largest 274 ms, none above 300 ms |
| Interrupted build | a transaction holding an old snapshot makes the build wait; `statement_timeout` 8 s → `canceling statement due to statement timeout`, index left `indisvalid = f`; `DROP INDEX`, then rebuild → valid |
| Rollback order | indexes dropped, function kept: the index-served form still answers (591 ms, sequential scan); function dropped afterwards: `function roosync_dashboard_tags_lower(jsonb) does not exist`. The predicate of before is untouched at every step |

## The gesture

At T-0 (19:35Z): migration absent, 53 sessions, no transaction older than 10 s, no lock on the
table, both legs of the day's dump present (1 344 212 241 bytes each).

```
docker exec -i postgres_production psql -U store_admin -d unified_store -X -v ON_ERROR_STOP=1 -f - < apply.sql
```

`apply.sql` = `\timing on`, `SET statement_timeout = '120s'`, lines 79–95 of the file, `ANALYZE`.
The session-level deadline is the one departure from the rehearsal file: a build that waits on an
old snapshot is cancelled and leaves an INVALID index, which is recoverable; a build that waits
forever is not. `psql` in autocommit mode runs each statement in its own transaction, as the
migration header requires for the `CONCURRENTLY` variant.

| Statement | Duration |
|---|---|
| `CREATE OR REPLACE FUNCTION` | 33 ms |
| `CREATE INDEX CONCURRENTLY … tags_lower` | 823 ms |
| `CREATE INDEX CONCURRENTLY … leading_token` | 1 296 ms |
| `ANALYZE` | 1 724 ms |

Server log since 19:38:00Z: 0 error, 0 lock wait, 0 cancelled statement, 0 terminated process.

## Control

```sql
SELECT c.relname, i.indisvalid, i.indisready, i.indislive, pg_size_pretty(pg_relation_size(c.oid))
  FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
 WHERE c.relname IN ('idx_roosync_dash_msgs_tags_lower','idx_roosync_dash_msgs_leading_token');
SELECT has_function_privilege('unified_store', 'roosync_dashboard_tags_lower(jsonb)', 'EXECUTE');
```

Expected: two rows, `indisvalid = t`; `true`. Measured 19:38Z: two rows valid, `true`, 0 invalid
index in the database.

## Measures on the live store

Seats' role, 19:42Z, key `workspace-CoursIA`, tags `degraded`/`repaired`, no `since` bound, the
query rewritten from the plans of the PR (not the requester's captured statements): index-served
form 20–49 ms over 5 passes (plan: `BitmapAnd` of the two census indexes with the key index, 491
heap blocks); predicate of before 434–605 ms over 3 passes (~48 690 buffers). Same 521 rows, same
order.

**The cold measure does not exist on the live store.** Wanting to read a plan without running it,
this lane ran the index-served form by mistake (a `sed 's/^/EXPLAIN /'` prefixes every line of a
file, so the statement that ran was the bare `SELECT`). The 14 pages of the two new indexes are
warm since. The only cold figures on real data are the rehearsal's, above: a measure on a copy,
not on the store. A cold measure on the store itself needs a restart of the cluster, which cuts
the fleet — not done.

## Rollback — the order matters

A reader that probed "both indexes valid" keeps that answer for the life of its process. Once any
host runs the code of ms#2210:

1. stop the RSM hosts, or plan to restart them right after step 2;
2. `DROP INDEX IF EXISTS idx_roosync_dash_msgs_leading_token;`
   `DROP INDEX IF EXISTS idx_roosync_dash_msgs_tags_lower;`
3. `DROP FUNCTION roosync_dashboard_tags_lower(jsonb);` — **last**.

Dropping the function first makes every census of a still-running probed host fail with
`function roosync_dashboard_tags_lower(jsonb) does not exist`. While no host carries the new code
(the state on 2026-12-15), step 3 has no effect on the fleet. The function body must not be
replaced by a different one either: the GIN index depends on it and would silently be wrong.

## Applying a client migration to the live store — procedure

1. Read the PR (state, every review with its state, every comment, the diff at the merge commit)
   and the issue; compare the requested SQL with the file at the commit.
2. Read the shapes of the live data the migration will walk.
3. Rehearse on a throwaway container: same image, same settings, the production schema and a copy
   of the tables concerned; check privileges for the seats' role, row equivalence, a second run,
   the failure path and the rollback.
4. Announce, check at T-0 (old transactions, locks, the day's dump), apply statement by statement
   under a session deadline, run the control, read the server log, report with the rollback.
5. A plan without executing it is `EXPLAIN` **without** `ANALYZE`, written in its own file.

## Lessons of 2026-12-15

- `docker inspect … {{range .Config.Env}}` prints `POSTGRES_PASSWORD`. Never dump the environment
  of the production container: select the fields needed.
- Git Bash rewrites a container path given as an argument (`/tmp/x` becomes a Windows path): feed
  files on standard input.
- A data-only copy of a table with a foreign key needs the parent table too.
- A background writer in a subshell needs `&` after the subshell; two "concurrent" runs of
  2026-12-15 were sequential before that was seen — check the timestamps, not the intent.
- The GDrive leg of the backups lives under `postgres-backups`:
  `G:\Mon Drive\Backups-Cloud\postgres-backups\myia-ai-01\unified_store\<date>`.
