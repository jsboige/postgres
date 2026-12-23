# Server observability — `log_lock_waits`, `track_io_timing`, `log_line_prefix %a`, `log_connections`

Status: batch 1 **applied in production on 2026-12-13** (07:27Z, reload only, no
session cut); batch 2 (`log_line_prefix = '%m [%p] app=%a '` and
`log_connections = on`) **applied on 2026-12-23** (02:32Z, reload only) — see
"Batch 2" at the end. Rollback: `ALTER SYSTEM RESET` + `pg_reload_conf()`.

## Why

Clients of the store cancel statements of their own: the server has no deadline
(`statement_timeout = 0`), so every `canceling statement due to statement timeout`
line in the server log is a query that ran longer than the deadline the client
set for itself. Measured on 2026-12-12 in `docker logs postgres_production`
(coverage 2026-12-03 16:25Z → 2026-12-12 19:00Z):

- **132 such cancellations since 2026-12-03**, always in bursts: 47 in the hour
  of 2026-12-10 01h, 18 on 2026-12-11 18h, 13 between 2026-12-12 16:51:22Z and
  17:04:03Z, 1 at 18:35:32Z. On the ai-01 client, the 18:35Z one is an archive
  batch read (`[archive-pg] batch read failed — the file answer stands`).
- The 2026-12-12 bursts fall inside the memory incident of the Docker VM opened
  by the vLLM lane at 19:19Z (35.2 GiB written to a RAM-backed layer since
  16:14Z, `earlyoom` active from 16:56Z). **Correlation, not proof.**
- The log cannot tell the two usual causes apart, because the server records
  neither: `log_lock_waits = off` (a statement waiting for a lock leaves no
  line) and `track_io_timing = off` (`pg_stat_io` reports `read_time = 0`).

The signature worth having is a **lock pile-up**: a DDL statement waits for a
long transaction, and because it asks for `ACCESS EXCLUSIVE` every later reader
of the table queues behind it. It looks exactly like a slow server, and it is
fixed by the client, not by the host.

## The two settings

| Setting | Default | Value | Applied by | Cost | What it writes |
|---|---|---|---|---|---|
| `log_lock_waits` | `off` | `on` | reload only | nothing measurable | one `LOG` block per lock wait that lasts more than `deadlock_timeout` (1 s): the waiter, the holder, the queue, the statement |
| `track_io_timing` | `off` | `on` | reload only | one clock read per I/O | nothing in the log; `pg_stat_io.read_time` / `write_time` stop being 0 |

Both have context `sighup`: `pg_reload_conf()` applies them, no session is cut,
`pending_restart` stays false. The mechanism is the lane's established one:
`ALTER SYSTEM` writes `postgresql.auto.conf`, which already carried
`idle_in_transaction_session_timeout = '300s'` (07/11) next to the `ssl` lines
the image writes at initdb. (`shared_buffers`, `work_mem` and `max_connections`
are the image's defaults in `postgresql.conf`, not entries of that file.)

## What the rehearsal showed (2026-12-12, PG 18.7, throwaway container)

Script: `scripts/monitoring/rehearse-observability-settings.sh`. It only names
`pg-reh-obs`; it never addresses `postgres_production` except for a read-only
state probe before and after.

- **Apply and rollback by reload**: both settings switch with
  `pending_restart = false`, `pg_file_settings` reports `applied = true`,
  `postgresql.auto.conf` holds two lines; `ALTER SYSTEM RESET` x2 brings the
  defaults back and empties the file.
- **With the defaults, a blocked statement leaves only** `ERROR: canceling
  statement due to statement timeout` and `STATEMENT: UPDATE t SET x=$1 WHERE
  id=$2`. Nothing says it was a lock.
- **With `log_lock_waits`**, one second into each wait the log names it:
  `process 162 still waiting for AccessShareLock on relation 16384 of database
  5` / `DETAIL: Process holding the lock: 159. Wait queue: 161, 162.` /
  `STATEMENT: SELECT id FROM t WHERE id >= $1`. The three waits of the rehearsal
  (row lock, table lock request, reader stuck behind it) are all identified.
- **No bound value is written**, with the defaults or with the settings: the
  statements went through the real driver (`pg`, extended protocol), and the
  rehearsal value appears 0 times in the log.
- **`track_io_timing` on**: `pg_stat_io` gives `read_ms` for client backends
  (0.2 ms for ~290 reads on the idle throwaway).
- **A SIGTERM sent from outside to one server process** ends that session only
  (`FATAL: terminating connection due to administrator command`); another
  session mid-query finished normally, and no crash recovery followed.

## What is deliberately not enabled

- `log_min_duration_statement`: it would write the text of every slow statement,
  and what the client's statements contain has not been audited.
- `log_disconnections`: 90 746 sessions in 11 h on 2026-12-12; `log_connections`
  was in this list until 2026-12-23 — see "Batch 2".
- `log_parameter_max_length = 0`: no measured leak to close — with the default,
  the real driver's path logs placeholders only.

## Check (read-only)

```powershell
docker exec postgres_production psql -U unified_store -d unified_store -c "select name, setting, source, pending_restart from pg_settings where name in ('log_lock_waits','track_io_timing') order by 1"
```

Expected before the apply: `off | default | f` twice. `pg_file_settings` (the
`applied` column) needs the administration account, over the local socket.

## Apply (production)

Preconditions: the rehearsal exits 0; no host incident is open on ai-01.

```powershell
docker exec -i postgres_production psql -U store_admin -d unified_store -v ON_ERROR_STOP=1 <<'SQL'
ALTER SYSTEM SET log_lock_waits = on;
ALTER SYSTEM SET track_io_timing = on;
SELECT pg_reload_conf();
SQL
```

Then verify: the check above shows `on | configuration file | f` twice; the
container is still `Up (healthy)`; the handshakes of the sweep still read
`PG OK`; sessions open before the reload are still listed in `pg_stat_activity`
(a reload cuts none).

## What the production apply showed (2026-12-13, 07:27Z)

- Preconditions read at the time: the rehearsal had exited 0 (16/16, throwaway
  PG 18.7); the host incident was closed (Docker Desktop restarted by the user at
  22:39:56Z); the Docker VM had 32.6 GiB available, 11.9 GiB of swap free and
  40 MB dirty.
- `pg_reload_conf()` returned `t`. Afterwards `pg_settings` reads
  `on | configuration file | f` for both settings, and `pg_file_settings`
  reports `applied = t` with no error.
- **No session was cut**: the server log carries no
  `terminating connection due to administrator command` and no
  `server process ... was terminated` between 07:00Z and 07:35Z. The session
  count moves on its own (48 → 61 → 45 within ten minutes) because the seats'
  clients recycle their connections — the log shows `Connection reset by peer`,
  which is the client closing.
- `pg_stat_io` stopped reporting zeros: `read_time` went from 0 to 2.82 ms over
  665 882 relation reads, `write_time` 7.61 ms.
- Both handshakes kept answering `PG OK` (published port and public address).

## Rollback

```powershell
docker exec -i postgres_production psql -U store_admin -d unified_store -v ON_ERROR_STOP=1 <<'SQL'
ALTER SYSTEM RESET log_lock_waits;
ALTER SYSTEM RESET track_io_timing;
SELECT pg_reload_conf();
SQL
```

## Reading the result at the next sweep

1. In the server-log window of the cycle, count `still waiting for`. Lines
   `… AccessShareLock on relation …` whose `DETAIL` names an `AccessExclusiveLock`
   requester in the queue = a pile-up: report the two statements to the client's
   owner (`myia-ai-01:roo-extensions`), it is a client-side transaction or DDL.
2. `canceling statement due to statement timeout` with no `still waiting` line in
   the same minutes = not locks. Look at I/O: `pg_stat_io` deltas of
   `read_time / reads` for `client backend` / `relation`, and at the memory of
   the Docker VM.
3. The sweep skill carries the counting recipe (§1c).

## First readings (2026-12-13, window 07:30Z → 19:00Z)

Read with `python -I scripts/monitoring/pg_serverlog_scan.py` on a
`docker logs -t --since 2026-12-13T07:30:00Z` dump (1 746 entries, 11.5 h).

- **One named lock wait.** 10:07:54Z: five sessions `still waiting for
  ShareLock on transaction 5386586`, `Process holding the lock: 43348`, while
  inserting an index tuple in `roosync_dashboard_locks`; statement
  `INSERT INTO roosync_dashboard_locks (lock_key, holder, acquired_at) VALUES
  ($1, $2::jsonb, NOW()) ON CONFLICT (lock_key) DO NOTHING`. All five acquired
  it after 3 160–3 175 ms. No cancellation and no deadlock in that hour.
- **Four statement timeouts, none of them a lock.** 15:00:40Z → 15:00:58Z, the
  same statement four times, and no `still waiting for` line in that window:
  `SELECT * FROM roosync_dashboard_messages WHERE archived_at IS NOT NULL AND
  (EXISTS (... tags ...) OR content ~* $2) AND dashboard_key = $3 ORDER BY
  created_at ASC, id ASC`. It is the `census` of an ai-01 RSM client
  (`[archive-pg] tagged census timed out`, four keys, tags degraded/repaired),
  cut by the client's own archive pool (`ARCHIVE_STATEMENT_TIMEOUT_MS = 2500`,
  `ARCHIVE_BATCH_TIMEOUT_MS = 3000` in `roosync-dashboard-store.ts`).
  Server-side, the same shape with nothing matching costs 473–531 ms on keys
  holding 24–45 MB of archived bodies, every block already in cache; one
  colder key (`global`) paid 261 ms of reads for 1 826 blocks. **Why it
  crossed 2.5 s at 15:00Z is not established**: durations are not logged
  (`log_min_duration_statement = -1`).
- **I/O time of the clients.** Row `client backend` / `relation` / `normal`:
  114 233 blocks read between the 07:30Z and the 19:00Z reading, for 33.9 s in
  total — about 0.3 ms per block. Since the server start the database served
  99.79 % of block requests from `shared_buffers` (1 GiB).
- **Still not measured.** WAL times read 0 because `track_wal_io_timing` is
  `off` (default). `pg_stat_database.temp_bytes` reads 1.19 GB since the
  server start and `log_temp_files` is `-1`, so the statements that spill are
  not named. Both would be new settings: rehearse, then announce, as for the
  first two.

## Batch 2 — application name in the prefix and connection logging (2026-12-23)

Asked by `myia-ai-01:roo-extensions` (roo-extensions#5330 and #5352): the log
could not say which seat caused an error (web1 measured on 2026-12-22 that
`log_line_prefix` was `%m [%p] `, while the clients already send
`roo-state-manager:<role>:<seat>:build-<id>`), and a successful connection
left no trace at all (the 2026-12-11 incident cannot be proven, nor a next one).

| Setting | Before | Value | Context | What it writes |
|---|---|---|---|---|
| `log_line_prefix` | `%m [%p] ` | `%m [%p] app=%a ` | `sighup` | `app=<name>` on every line of a session that sent an application name, `app= ` otherwise |
| `log_connections` | empty (off) | `on` | `superuser-backend` | 3 `LOG` lines per connection: `connection received: host=… port=…`, `connection authenticated: user="…" method=… (…/pg_hba.conf:N)`, `connection authorized: user=… database=… application_name=… ‹SSL enabled (…)›` |

PG 18 note: `log_connections` is a string list (`receipt`, `authentication`,
`authorization`, `setup_durations`, `all`; `on` is kept as the first three) and
its context is `superuser-backend`, not `sighup`: a reload is still enough
because the postmaster takes the new value from the config file and hands it to
each subsequently-started backend (`src/backend/utils/misc/guc.c`, PGC_BACKEND
case). Rehearsal confirmed it: `pending_restart = false`, new backends see it.

### Rehearsal (2026-12-23 02:30–02:31Z, throwaway PG 18.7 `pg-reh-log`, removed after)

Script: `.tmp/obs-20261223/rehearse-log-connections.sh` (throwaway only; password
`reh`; production read-only). Observed:

- `ALTER SYSTEM` ×2 + `pg_reload_conf()` → `pg_settings` shows the new values
  with `pending_restart = f`, `pg_file_settings` reports `applied = t`.
- On the three connection lines the prefix reads **`app=[unknown]`** (the
  application name is not set yet): the name is in the text of the
  `connection authorized: … application_name=…` line, and `app=<name>` on every
  later line of that session. Lines with no application name read `app= `.
- A bounded error from `PGAPPNAME=roo-state-manager:probe:myia-web1` logs
  `app=roo-state-manager:probe:myia-web1 ERROR: division by zero` and its
  `STATEMENT: SELECT 1/0` with the same prefix.

### Production apply (2026-12-23 02:32:12Z)

- 66 sessions before, 67 after; container `Up (healthy)`; both handshakes
  `PG OK`; 0 line `terminated` / `shutting down` in the log after the reload.
- Log: `received SIGHUP, reloading configuration files`, then
  `app= LOG: parameter "log_line_prefix" changed to "%m [%p] app=%a "` and
  `parameter "log_connections" changed to "on"`. `pg_settings`: both
  `source = configuration file`, `pending_restart = f`.
- First remote connection lines (02:32:13Z):
  `02:32:13.756 UTC [29667] app=[unknown] LOG: connection authorized: user=unified_store database=unified_store application_name=roo-state-manager:writer:myia-web1:build-688fc036236d89f4 SSL enabled (protocol=TLSv1.3, cipher=TLS_AES_256_GCM_SHA384, bits=256)`.
  Sessions without application name (gateway, psql) read `app= ` / no
  `application_name=` in the message.
- Bounded error probe (lane, not web1): local socket, `app=roo-state-manager:probe:myia-ai-01`,
  `SELECT 1/0` → `02:32:26.577 UTC [29733] app=roo-state-manager:probe:myia-ai-01 ERROR: division by zero`
  + `STATEMENT: SELECT 1/0`; connection lines of the same pid read
  `app=[unknown] LOG: connection received: host=[local]`.
- **Volume**: 93 connections in the first 35 s (reader pools of the seats
  reconnect about 2–4 times a second) ⇒ 3 lines each ≈ 100–150 MB/day.
  The container's log driver is `local` with no rotation
  (`HostConfig.LogConfig = {"Type":"local","Config":{}}`); C: has 390 GiB free.
  **Follow-up**: add `logging: {driver: local, options: {max-size: 50m,
  max-file: 3}}` to `docker-compose.production.yml` at the next planned
  recreate (step 2 of #5072); not done on 2026-12-23 (a recreate cuts the
  service; freeze of 2026-12-17).
- The scanner `scripts/monitoring/pg_serverlog_scan.py` reads the new prefix
  (self-test 21/21; re-read on the rehearsal log lines: 5 received / 5
  authenticated / 5 authorized, errors by application name).

### Check / rollback (batch 2)

```sql
select name, setting, source, pending_restart from pg_settings
  where name in ('log_line_prefix','log_connections');
-- rollback
ALTER SYSTEM RESET log_line_prefix;
ALTER SYSTEM RESET log_connections;
SELECT pg_reload_conf();
```
