<#
.SYNOPSIS
    Postgres lane surveillance sweep (12h cadence) — local probes only, read-only.

.DESCRIPTION
    One-shot probe bundle for the myia-ai-01:postgres surveillance lane. Covers:
    container health, DB vitals (row counts, per-machine writers, ingest
    staleness, size, ssl, connections), today's backup state on BOTH legs
    (GDrive offsite + USB F: local), schtask last result, disk floors (C: hosts
    the Docker VHDX), and TCP reachability (localhost:5433 + pg.myia.io:5432).

    Non-goals (agent-side, see .claude/skills/pg-sweep): threshold judgement,
    self-heal re-run of the backup, inbox triage, dashboard [DONE], cron re-arm.

.NOTES
    Read-only; never echoes the DB password (docker exec uses trust inside the
    container). Probes modeled on qdrant_lane_sweep.ps1 (proven since 2026-08-17).
#>
$ErrorActionPreference = 'SilentlyContinue'

Write-Output '=== 1. CONTAINER ==='
docker ps -a --filter 'name=postgres_production' --format '{{.Names}} | {{.Image}} | {{.Status}} | {{.Ports}}'

Write-Output '=== 2. DB VITALS ==='
$sql = @"
SELECT 'conversations='||count(*) FROM conversations
UNION ALL SELECT 'messages='||count(*) FROM messages
UNION ALL SELECT 'ingest_staleness_h='||round(extract(epoch from (now()-max(ingested_at)))/3600.0,1) FROM conversations
UNION ALL SELECT 'last_ingest_utc='||coalesce(max(ingested_at)::text,'none') FROM conversations
UNION ALL SELECT 'last_activity_utc='||coalesce(max(last_ts)::text,'none') FROM conversations
UNION ALL SELECT 'activity_staleness_min='||round(extract(epoch from (now()-max(last_ts)))/60.0,0) FROM conversations
UNION ALL SELECT 'db_size='||pg_size_pretty(pg_database_size('unified_store'))
UNION ALL SELECT 'ssl='||current_setting('ssl')
UNION ALL SELECT 'active_connections='||count(*) FROM pg_stat_activity WHERE datname='unified_store'
"@
docker exec postgres_production psql -U unified_store -d unified_store -t -A -c $sql 2>&1

Write-Output '--- rows by machine (top)'
docker exec postgres_production psql -U unified_store -d unified_store -t -A -c "SELECT machine_id||'='||count(*) FROM conversations GROUP BY machine_id ORDER BY count(*) DESC;" 2>&1

# 2026-12-11, roo-extensions#5072 option (c) step 1: the account the 9 seats use is no longer a
# superuser (store_admin is). `true` on the fleet line = a regression or an undone rollback.
Write-Output '=== 2c. ROLES (#5072 : le compte de la flotte ne doit pas etre superutilisateur) ==='
docker exec postgres_production psql -U unified_store -d unified_store -t -A -c "SELECT rolname||' | super='||rolsuper||' createdb='||rolcreatedb||' createrole='||rolcreaterole||' login='||rolcanlogin FROM pg_roles WHERE rolname NOT LIKE 'pg\_%' ORDER BY oid;" 2>&1
docker exec postgres_production psql -U unified_store -d unified_store -t -A -c "SELECT 'fleet_role_super='||rolsuper FROM pg_roles WHERE rolname='unified_store' UNION ALL SELECT 'admin_role_super='||coalesce((SELECT rolsuper FROM pg_roles WHERE rolname='store_admin')::text,'absent') UNION ALL SELECT 'public_tables='||count(*)||' owned_by_fleet='||count(*) FILTER (WHERE c.relowner=(SELECT oid FROM pg_roles WHERE rolname='unified_store')) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public' AND c.relkind='r';" 2>&1

# activity_staleness_min reads conversations.last_ts, and that row is upserted on
# every refresh even when NO message row lands (2026-12-10: the coordinator's own
# conversation showed last_ts = now while its stored messages had stopped 90 h
# earlier). The message rows are the store: measure their freshness per seat.
#   last_msg_age_min  = age of the newest STORED message, among the conversations
#                       the seat refreshed during the last 2 h
#   stalled           = those conversations whose stored messages end > 30 min before
#                       the activity the seat declares (messages not landing)
#   NO_TOUCH_2H       = the seat refreshed no conversation row for 2 h
# Known client cause of `stalled` (not a server fault): a session resumed in a new
# process after a compaction starts a new parent chain; the indexer maps only that
# chain, and the writer skips every row whose seq is <= the stored high-water mark.
Write-Output '=== 2b. FRAICHEUR PAR SIEGE (niveau message) ==='
$sqlFresh = @"
SELECT machine_id
  ||' | last_msg_age_min='||coalesce(round(extract(epoch from (now()-max(mx)))/60.0,0)::text,'n/a')
  ||' | convs_touched_2h='||count(*)
  ||' | stalled='||count(*) FILTER (WHERE mx IS NULL OR mx < last_ts - interval '30 minutes')
FROM (SELECT c.machine_id, c.last_ts, (SELECT max(m.ts) FROM messages m WHERE m.task_id = c.task_id) AS mx
        FROM conversations c WHERE c.last_ts > now() - interval '2 hours') x
GROUP BY machine_id
UNION ALL
SELECT machine_id||' | NO_TOUCH_2H last_row_age_min='||round(extract(epoch from (now()-max(last_ts)))/60.0,0)
FROM conversations GROUP BY machine_id HAVING max(last_ts) <= now() - interval '2 hours'
ORDER BY 1
"@
docker exec postgres_production psql -U unified_store -d unified_store -t -A -c $sqlFresh 2>&1
$sqlStall = @"
SELECT 'fleet_stalled_convs='||count(*)||' | stored_rows_ahead_of_declared='||coalesce(sum(n - mc),0)
FROM (SELECT c.last_ts, c.msg_count AS mc, (SELECT count(*) FROM messages m WHERE m.task_id = c.task_id) AS n,
             (SELECT max(m.ts) FROM messages m WHERE m.task_id = c.task_id) AS mx
        FROM conversations c WHERE c.last_ts > now() - interval '2 hours') x
WHERE mx IS NULL OR mx < last_ts - interval '30 minutes'
"@
docker exec postgres_production psql -U unified_store -d unified_store -t -A -c $sqlStall 2>&1

Write-Output '=== 3. BACKUP DU JOUR (GDrive offsite + USB F: local) ==='
$stamp = Get-Date -Format 'yyyyMMdd'
$today = Get-Date -Format 'yyyy-MM-dd'
$log   = "D:\postgres\myia_postgres\backups\logs\pgdump-backup-$stamp.log"
if (Test-Path $log) {
    Write-Output "log($stamp) tail:"
    Get-Content $log -Tail 3 | ForEach-Object { "  $_" }
} else { Write-Output "LOG $stamp ABSENT (normal avant ~02:40, le schtask est a 02:33/03:33 selon heure d'ete)" }

foreach ($leg in @(
    @{ name = 'offsite_GDrive'; path = "G:\Mon Drive\Backups-Cloud\postgres-backups\myia-ai-01\unified_store" },
    @{ name = 'local_USB_F'  ; path = 'F:\Backups\postgres-backups\myia-ai-01\unified_store' }
)) {
    $dump = Join-Path $leg.path "$today\unified_store-$stamp.dump"
    if (Test-Path $dump) {
        $mb = [math]::Round((Get-Item $dump).Length/1MB,1)
        Write-Output "dump_$($leg.name)=$today OK (${mb} MB)"
    } else { Write-Output "dump_$($leg.name)=$today ABSENT ($($leg.path))" }
}
Write-Output '--- schtask'
schtasks /query /tn 'Postgres-Dump-Daily' /v /fo LIST 2>&1 | Select-String 'Derni.re ex.cution|R.sultat|Prochaine ex.cution|Statut'

Write-Output '=== 4. DISQUES (C: heberge le VHDX docker_data) ==='
Get-Volume | Where-Object { $_.DriveLetter -in 'C','D','F' } |
    ForEach-Object { "$($_.DriveLetter): free=$([math]::Round($_.SizeRemaining/1GB))GB / $([math]::Round($_.Size/1GB))GB" }

Write-Output '=== 5. ENDPOINT TCP ==='
foreach ($t in @(@{h='localhost';p=5433}, @{h='pg.myia.io';p=5432})) {
    $c = [System.Net.Sockets.TcpClient]::new()
    try {
        $task = $c.ConnectAsync($t.h, $t.p)
        if ($task.Wait(5000) -and $c.Connected) { Write-Output "$($t.h):$($t.p) -> OPEN" }
        else { Write-Output "$($t.h):$($t.p) -> CLOSED/TIMEOUT" }
    } catch { Write-Output "$($t.h):$($t.p) -> FAIL ($($_.Exception.InnerException.Message))" }
    finally { $c.Dispose() }
}

# A live container is not a live port: a WSL VM stop on the host drops the Docker
# NAT publish rules, and a container that is "Up (healthy)" then has a dead port
# (2026-11-28, 02:03:45Z -> 02:17:40Z: PostgreSQL ready, clients in pg-unavailable).
# A TCP connect does not see that; a real PostgreSQL handshake does. Both probes run
# from inside the container (password read from the container env, never printed):
#   host-published  -> host.docker.internal:5433, i.e. the Docker publish rule itself
#   public          -> pg.myia.io:5432, the Freebox NAT to ai-01:5433 (hairpin)
Write-Output '=== 6. ENDPOINT PROTOCOLE (handshake PostgreSQL reelle) ==='
foreach ($t in @(@{ name = 'host-published'; host = 'host.docker.internal'; port = 5433 },
                 @{ name = 'public'         ; host = 'pg.myia.io'        ; port = 5432 })) {
    $sh = 'export PGPASSWORD=$POSTGRES_PASSWORD PGCONNECT_TIMEOUT=8; psql -h __HOST__ -p __PORT__ -U unified_store -d unified_store -tAc ''select 1'' 2>&1'
    $sh = $sh.Replace('__HOST__', $t.host).Replace('__PORT__', "$($t.port)")
    $r  = (docker exec postgres_production sh -c $sh | Out-String).Trim()
    if ($LASTEXITCODE -eq 0 -and $r -match '^1') { Write-Output "$($t.name) ($($t.host):$($t.port)) -> PG OK" }
    else { Write-Output "$($t.name) ($($t.host):$($t.port)) -> PG FAIL exit=$LASTEXITCODE out=$($r -replace '\s+',' ')" }
}
