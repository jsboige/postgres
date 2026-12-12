<#
.SYNOPSIS
    Real PostgreSQL handshakes through the two paths the seats use (read-only).

.DESCRIPTION
    Called by pg_lane_sweep.ps1 (section 6); run alone to rehearse against a throwaway
    container. Both probes run from inside the container, with the password of the container's
    own environment (never printed):
      host-published -> host.docker.internal:<PublishedPort>   the Docker publish rule itself
      public         -> <PublicHost>:<PublicPort>              the box NAT to this host

    Three answers:
      PG OK                the shared role opens the store over this path
      PG OK (access list)  the server ANSWERED and refused the shared role before the password:
                           the #5072 (b) cap is in force and the shared role has left its access
                           list (the last gesture of that plan). Expected then - and nothing else
                           is proven: neither the password nor a nominative seat.
      PG FAIL              no answer, or any other answer

    A live container is not a live port (2026-11-28): a WSL VM stop on the host drops the Docker
    NAT publish rules while the container stays "Up (healthy)". A TCP connect does not see that;
    this handshake does, because a session and a refusal by pg_hba both come from the server.
    A refusal by the access list while the shared role is still ON that list is a PG FAIL: it
    would mean the seats are cut.

.NOTES
    Read-only. Parameters exist for a rehearsal; production needs none of them.
#>
param(
    [string]$Container     = 'postgres_production',
    [int]   $PublishedPort = 5433,
    [string]$PublicHost    = 'pg.myia.io',
    [int]   $PublicPort    = 5432
)
$ErrorActionPreference = 'SilentlyContinue'

# The access-list rule of the #5072 (b) cap (empty when the cap is not installed).
$grep = 'grep -E "^host[[:space:]]+unified_store[[:space:]]+[^[:space:]]+[[:space:]]+all[[:space:]]+scram-sha-256" "$PGDATA/pg_hba.conf" | head -n 1'
$list  = (docker exec $Container sh -c $grep | Out-String).Trim()
$capped = $list.Length -gt 0
$listed = $false
if ($capped) {
    $fields = $list -split '\s+'          # TYPE DATABASE USER ADDRESS METHOD
    if ($fields.Count -ge 3) { $listed = ($fields[2] -split ',') -contains 'unified_store' }
}

foreach ($t in @(@{ name = 'host-published'; host = 'host.docker.internal'; port = $PublishedPort },
                 @{ name = 'public'        ; host = $PublicHost       ; port = $PublicPort })) {
    $sh = 'export PGPASSWORD=$POSTGRES_PASSWORD PGCONNECT_TIMEOUT=8; psql -h __HOST__ -p __PORT__ -U unified_store -d unified_store -tAc ''select 1'' 2>&1'
    $sh = $sh.Replace('__HOST__', $t.host).Replace('__PORT__', "$($t.port)")
    $r  = (docker exec $Container sh -c $sh | Out-String).Trim()
    $rc = $LASTEXITCODE
    $label = "$($t.name) ($($t.host):$($t.port))"
    if ($rc -eq 0 -and $r -match '^1') {
        Write-Output "$label -> PG OK"
    }
    elseif ($r -match 'pg_hba\.conf rejects connection|no pg_hba\.conf entry') {
        if ($capped -and -not $listed) {
            Write-Output "$label -> PG OK (access list: the #5072 (b) cap is in force and the shared role has left it; the server answers and refuses it before the password - expected after the last gesture of that plan)"
        } else {
            Write-Output "$label -> PG FAIL (refused by pg_hba whereas the shared role should pass: cap installed=$capped, shared role on the access list=$listed) out=$($r -replace '\s+',' ')"
        }
    }
    else {
        Write-Output "$label -> PG FAIL exit=$rc out=$($r -replace '\s+',' ')"
    }
}
