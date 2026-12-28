<#
.SYNOPSIS
    Who connects to the published PostgreSQL port: paired snapshots, host side and server side. Read-only.

.DESCRIPTION
    The server sees one source address for every session (the Docker gateway, 172.17.0.1) and
    log_connections is off: the server log cannot tell a seat from a stranger, not even for a
    refused password. The host can. The published port is a host socket, so Get-NetTCPConnection
    gives the real peer address of each connection.

    Fleet sessions come and go by dozens a minute, machine by machine. A few paired snapshots
    (peer address on the host, fleet lane on the server through pg_stat_activity.application_name)
    therefore let an address be matched to a machine. An address is ATTRIBUTED when, in every
    snapshot where it holds a connection, that machine holds about the same number of sessions
    (within 2, the two readings being a second apart), and the machine is not left with several
    sessions while the address is gone (one snapshot of skew allowed). Skew is tolerated, never a
    profile: one hole where the address holds connections and the machine none (two from six
    snapshots with a connection on), and from six snapshots on one isolated reading more than 2
    apart; two holes or two off readings in a row, or two off readings in all, are another
    profile. Three snapshots with a connection are the minimum: below that, nothing is concluded.
    When several machines pass the tolerance, the smallest distance over all snapshots decides; a
    tie is reported ambiguous. Seats can hold the same count in every snapshot (2026-12-19: web1
    and web2 at 2, then 3, then 0): each of their addresses passes for both seats. Such a group is
    settled when it counts as many public addresses as seats that are free, a seat being taken
    when another public address is measured as its own: one address left for one seat is that
    seat's (18:59Z: 51.75.200.22 tied between web1 and web2, 37.187.180.135 read web1's), several
    addresses for as many seats are the group's, which is which not being known. A lone address for
    several free seats, or one address more than free seats, keeps the ambiguity. Section 2 also
    prints, for every measured address, how many connections it holds above its seat's sessions
    (host reading minus server reading): two or more snapshots beyond 2 are connections that stay
    established without becoming sessions, a note in section 4, not an exit code. Addresses
    change; re-measure, never copy the table below.

    Measured on production 2026-12-15 (three 8-snapshot runs, 07:26-08:02Z): 51.75.200.22 = web2,
    37.187.180.135 = web1, 127.0.0.1 = ai-01, 92.184.113.10 = po-2027, 192.168.0.54 = po-2028
    (one run, same profile as 6,6,6 with one hole). 2026-12-16: 92.184.113.201 = po-2027 again
    (18:54Z; its address changed twice in two days). Nothing is written anywhere.

    Read as the administration account since 2026-12-27 (-AdminRole). Measured that day (06:51-06:53Z, a
    session held under another role): a role that is neither superuser nor member of pg_read_all_stats
    (unified_store, the reader until then) sees usename and application_name of another role's session,
    but backend_type, state and client_addr as NULL. The filter backend_type = 'client backend' then
    dropped every seat-role session. The tool had been blind to the pilot seat since its switch
    (2026-12-24): no false verdict measured, loopback not being judged, but the next seat to switch
    would have made its address unattributable. A reader without full visibility is now refused.

.PARAMETER Container       container name (default postgres_production)
.PARAMETER AdminRole       account psql reads with: the lane's administration account, over the
                           container's local socket (default store_admin). It must see the sessions
                           of every role; its own local sessions are never counted as outside the fleet
.PARAMETER Port            host port the container publishes (default 5433)
.PARAMETER Samples         number of paired snapshots (default 8)
.PARAMETER IntervalSeconds pause between two snapshots (default 7)
.PARAMETER PublicHost      name the base is reached through from outside; its resolved address is
                           the site's box, and LAN seats reaching the base through it show that
                           address (hairpin NAT): they are listed, not judged (default pg.myia.io)
.PARAMETER FleetPrefix     application_name prefix of the fleet's sessions (default roo-state-manager:)
.PARAMETER SelfTest        run the matcher on the snapshots of 2026-12-15 and 2026-12-16, touch nothing

.EXITCODES
    0  every public address is attributed (to one seat, or to a group of seats with the same count)
       and no session of another role sits outside the fleet prefix
    1  a public address is not attributed (not matched, ambiguous: a lone address for several
       seats, more addresses than free seats; or seen too little)
    2  a client session under a role outside the fleet (neither unified_store nor a member of
       store_fleet) carries no fleet prefix (role, address, state and start time are listed); the
       administration account's own local sessions are not counted
    3  the tool could not measure (psql failed through docker, or the reading account cannot see the
       sessions of other roles)

.NOTES
    psql runs as the administration account over the container's local socket; it only reads
    pg_stat_activity (pg_lane_sweep.ps1 still reads as the fleet role: none of its queries filters on a
    column hidden to that role). Sessions of the fleet role without application_name are a NOTE, not a
    failure: measured 2026-12-15, short reads of roosync_dashboards over the gateway every ~20 s,
    TLS on or off (the lane's own pg_dump and section 6 probe look the same).
    A seat role without application_name is the same note: since a seat switches to its role, the
    seat's own dashboard reader connects under it (measured 2026-12-28 on the ai-01 seat: ~9.5 short
    unnamed connections a minute, none in TLS). The role names the seat, so it is reported, not
    flagged; only a role outside the fleet keeps exit 2.
#>
param(
    [string]$Container       = 'postgres_production',
    [string]$AdminRole       = 'store_admin',
    [int]   $Port            = 5433,
    [int]   $Samples         = 8,
    [int]   $IntervalSeconds = 7,
    [string]$PublicHost      = 'pg.myia.io',
    [string]$FleetPrefix     = 'roo-state-manager:',
    [switch]$SelfTest
)
$ErrorActionPreference = 'SilentlyContinue'

function Get-AddressClass {
    param([string]$Address, [string[]]$SiteAddresses)
    if ($SiteAddresses -contains $Address) { return 'site' }
    $ip = $null
    if (-not [System.Net.IPAddress]::TryParse($Address, [ref]$ip)) { return 'inconnue' }
    if ($ip.IsIPv4MappedToIPv6) { $ip = $ip.MapToIPv4() }
    if ([System.Net.IPAddress]::IsLoopback($ip)) { return 'loopback' }
    $b = $ip.GetAddressBytes()
    if ($ip.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
        if ($b[0] -eq 10) { return 'privee' }
        if ($b[0] -eq 172 -and $b[1] -ge 16 -and $b[1] -le 31) { return 'privee' }
        if ($b[0] -eq 192 -and $b[1] -eq 168) { return 'privee' }
        if ($b[0] -eq 169 -and $b[1] -eq 254) { return 'privee' }
        return 'publique'
    }
    if (($b[0] -band 0xFE) -eq 0xFC) { return 'privee' }                        # fc00::/7
    if ($b[0] -eq 0xFE -and ($b[1] -band 0xC0) -eq 0x80) { return 'privee' }    # fe80::/10
    return 'publique'
}

# Kind: 'measured' (one machine), 'ambiguous' (several), 'too-few' (less than 3 snapshots with a
# connection), 'none'. Detail names the closest machine when there is no match.
function Find-MachineForAddress {
    param([int[]]$HostCounts, [hashtable]$MachineCounts)
    $present = @()
    for ($i = 0; $i -lt $HostCounts.Count; $i++) { if ($HostCounts[$i] -gt 0) { $present += $i } }
    if ($present.Count -lt 3) {
        return [pscustomobject]@{ Kind = 'too-few'; Machines = @(); Detail = "$($present.Count) snapshot(s) with a connection, 3 needed" }
    }
    $matched = @(); $matchedScore = @{}; $closest = ''; $closestNear = -1
    $machines = @($MachineCounts.Keys | Sort-Object)
    # The host reading precedes the server one by about a second: a session of seconds can appear
    # in one only, and a pool can close between the two readings. A snapshot where the address
    # holds connections and the machine holds none is a hole: one isolated hole is overlap (two
    # with 6+ snapshots), two in a row are a different profile. A reading more than 2 apart is an
    # off reading: from 6 snapshots with a connection on, one isolated is overlap too (measured
    # 2026-12-16 18:54Z: po-2027, 13 of 16 readings within 1, one at 6); two in a row, or two in
    # all, are a different profile. A machine holding 2+ sessions while the address is gone counts
    # against it as well.
    $allowedHoles = 1; $allowedOff = 0
    if ($present.Count -ge 6) { $allowedHoles = 2; $allowedOff = 1 }
    $offBy = @{}; $holesBy = @{}
    foreach ($m in $machines) {
        $p = $MachineCounts[$m]
        $near = 0; $nonHole = 0; $holes = 0; $run = 0; $maxRun = 0; $off = 0; $offRun = 0; $maxOffRun = 0
        foreach ($i in $present) {
            if ($p[$i] -eq 0) { $holes++; $run++; if ($run -gt $maxRun) { $maxRun = $run }; $offRun = 0; continue }
            $run = 0; $offRun = 0; $nonHole++
            $d = [math]::Abs($HostCounts[$i] - $p[$i])
            if ($d -le 1) { $near++ }
            if ($d -gt 2) { $off++; $offRun++; if ($offRun -gt $maxOffRun) { $maxOffRun = $offRun } }
        }
        $offBy[$m] = $off; $holesBy[$m] = $holes
        if ($near -gt $closestNear) { $closestNear = $near; $closest = $m }
        if ($nonHole -lt 3) { continue }                        # never there long enough to judge
        if (($near * 3) -lt ($nonHole * 2)) { continue }        # two thirds of the readings within 1
        if ($holes -gt $allowedHoles -or $maxRun -ge 2) { continue }
        if ($off -gt $allowedOff -or $maxOffRun -ge 2) { continue }
        $absentWhileThere = 0
        for ($i = 0; $i -lt $p.Count; $i++) { if ($HostCounts[$i] -eq 0 -and $p[$i] -ge 2) { $absentWhileThere++ } }
        if ($absentWhileThere -le 1) {
            # Several machines can pass the tolerance (a quiet one resembles a busy one): keep the
            # closest profile only. Distance over every snapshot, holes and absent-side included.
            $score = 0
            for ($i = 0; $i -lt $HostCounts.Count; $i++) { $score += [math]::Abs($HostCounts[$i] - $p[$i]) }
            $matched += $m; $matchedScore[$m] = $score
        }
    }
    if ($matched.Count -ge 1) {
        $best = ($matched | ForEach-Object { $matchedScore[$_] } | Measure-Object -Minimum).Minimum
        $top = @($matched | Where-Object { $matchedScore[$_] -eq $best } | Sort-Object)
        if ($top.Count -eq 1) {
            return [pscustomobject]@{ Kind = 'measured'; Machines = @($top[0]); Detail = '' }
        }
        return [pscustomobject]@{ Kind = 'ambiguous'; Machines = $top; Detail = 'plusieurs machines ont le meme profil' }
    }
    return [pscustomobject]@{ Kind = 'none'; Machines = @(); Detail = "plus proche : $closest ($closestNear/$($present.Count) instantanes a 1 pres ; $($offBy[$closest]) a plus de 2, $($holesBy[$closest]) trou(s))" }
}

# Connections an address holds above the sessions of its seat, snapshot by snapshot (host reading
# minus server reading). A session opening reads +1 or +2 for one snapshot. More than 2, and more
# so several snapshots in a row, are connections that stay established without becoming sessions
# (measured 2026-12-19 07:00Z: 92.184.113.152 held on average 2.2 more connections than po-2027
# had sessions, 6 at most, on a saturated link, while the server log counted hundreds of TLS
# handshakes cut). A reading, not a verdict: which side cuts the handshake is not known here.
function Get-HostExcess {
    param([int[]]$HostCounts, [int[]]$SeatCounts)
    $over = 0; $max = 0; $run = 0; $maxRun = 0; $sum = 0; $n = 0
    for ($i = 0; $i -lt $HostCounts.Count; $i++) {
        $e = $HostCounts[$i]
        if ($i -lt $SeatCounts.Count) { $e = $HostCounts[$i] - $SeatCounts[$i] }
        if ($HostCounts[$i] -gt 0) { $sum += $e; $n++ }
        if ($e -gt $max) { $max = $e }
        if ($e -gt 2) { $over++; $run++; if ($run -gt $maxRun) { $maxRun = $run } } else { $run = 0 }
    }
    $mean = 0
    if ($n -gt 0) { $mean = [math]::Round($sum / $n, 1) }
    return [pscustomobject]@{ Over = $over; Max = $max; MaxRun = $maxRun; Mean = $mean; N = $n }
}

# Seats holding the same count in every snapshot make each of their addresses pass for both, so
# address by address they read ambiguous (measured 2026-12-19 07:00Z: web1 and web2, exit 1 twice).
# The group is settled when it counts as many public addresses as seats that are free, a seat being
# taken when another public address is measured as its own: the addresses are the group's, one
# each. One address more than free seats means a stranger may be there; a lone address for several
# free seats cannot be told from a stranger imitating the count. A seat taken elsewhere leaves one
# address for one seat, which is that seat's (measured 2026-12-19 18:59Z: web1 and web2 at 2
# sessions each, each absent from one snapshot where 51.75.200.22 held 2, so the address tied
# between both and the run returned exit 1; 37.187.180.135 was measured as web1's own).
# Returns address -> the seats it can still be (non-empty when settled).
function Resolve-AddressGroups {
    param([hashtable]$Verdicts)        # address -> Find-MachineForAddress result
    $groups = @{}                      # seats (sorted, comma-joined) -> addresses
    foreach ($a in $Verdicts.Keys) {
        $r = $Verdicts[$a]
        if ($r.Kind -ne 'ambiguous') { continue }
        $k = @($r.Machines) -join ','
        if (-not $groups.ContainsKey($k)) { $groups[$k] = @() }
        $groups[$k] = @($groups[$k]) + $a
    }
    $settled = @{}
    foreach ($k in $groups.Keys) {
        $free = @()
        foreach ($m in @($k -split ',')) {
            $taken = $false
            foreach ($a in $Verdicts.Keys) {
                $r = $Verdicts[$a]
                if ($r.Kind -eq 'measured' -and @($r.Machines).Count -eq 1 -and @($r.Machines)[0] -eq $m) { $taken = $true }
            }
            if (-not $taken) { $free += $m }
        }
        if ($free.Count -ge 1 -and @($groups[$k]).Count -eq $free.Count) {
            foreach ($a in $groups[$k]) { $settled[$a] = $free }
        }
    }
    return $settled
}

# ---------------------------------------------------------------- self-test
if ($SelfTest) {
    # Paired snapshots read on production, 2026-12-15 07:26:44Z to 07:27:43Z.
    $hostS = [ordered]@{
        '127.0.0.1'       = @(19, 18, 18, 4, 3, 3, 6, 18)
        '192.168.0.54'   = @(7, 0, 0, 0, 0, 6, 6, 6)
        '90.65.170.144'  = @(26, 30, 30, 23, 16, 16, 13, 21)
        '51.75.200.22'   = @(0, 4, 4, 4, 4, 0, 0, 0)
        '37.187.180.135' = @(0, 0, 1, 1, 1, 1, 0, 1)
    }
    $pgS = [ordered]@{
        'myia-ai-01'  = @(19, 18, 17, 3, 3, 3, 6, 18)
        'myia-po-2023' = @(15, 14, 14, 5, 0, 1, 10, 10)
        'myia-po-2024' = @(1, 4, 5, 7, 9, 6, 5, 3)
        'myia-po-2025' = @(0, 0, 0, 9, 9, 9, 0, 0)
        'myia-po-2026' = @(11, 11, 11, 3, 0, 0, 0, 8)
        'myia-po-2028' = @(0, 0, 0, 0, 6, 6, 6, 6)
        'myia-web1'    = @(0, 0, 1, 1, 1, 0, 0, 1)
        'myia-web2'    = @(0, 4, 4, 4, 2, 0, 0, 0)
    }
    $site = @('90.65.170.144')
    $pass = 0; $fail = 0
    function Assert([bool]$Condition, [string]$Label) {
        if ($Condition) { $script:pass++; Write-Output "  ok    $Label" }
        else { $script:fail++; Write-Output "  FAIL  $Label" }
    }
    Write-Output '=== SELF-TEST pg_peer_map (snapshots of 2026-12-15) ==='
    $r = Find-MachineForAddress $hostS['51.75.200.22'] $pgS
    Assert ($r.Kind -eq 'measured' -and $r.Machines[0] -eq 'myia-web2') '51.75.200.22 = myia-web2 (measured)'
    $r = Find-MachineForAddress $hostS['37.187.180.135'] $pgS
    Assert ($r.Kind -eq 'measured' -and $r.Machines[0] -eq 'myia-web1') '37.187.180.135 = myia-web1 (measured)'
    $r = Find-MachineForAddress $hostS['127.0.0.1'] $pgS
    Assert ($r.Kind -eq 'measured' -and $r.Machines[0] -eq 'myia-ai-01') '127.0.0.1 = myia-ai-01 (measured)'
    $r = Find-MachineForAddress $hostS['90.65.170.144'] $pgS
    Assert ($r.Kind -eq 'none') 'the box address matches no single machine (several seats behind it)'
    $r = Find-MachineForAddress $hostS['192.168.0.54'] $pgS
    Assert ($r.Kind -eq 'measured' -and $r.Machines[0] -eq 'myia-po-2028') '192.168.0.54 = myia-po-2028 (same 6,6,6 profile, one hole)'
    # Second live run (07:55-07:56Z): 92.184.113.10 = [2,1,6,5,5,5,0,0], po-2027 = [2,0,5,5,5,0,0,0]:
    # one hole (snapshot 2) and one snapshot where the pool closed between the readings (6).
    $pgU = @{ 'myia-po-2027' = @(2, 0, 5, 5, 5, 0, 0, 0); 'myia-po-2023' = @(15, 14, 14, 5, 0, 1, 10, 10) }
    $r = Find-MachineForAddress @(2, 1, 6, 5, 5, 5, 0, 0) $pgU
    Assert ($r.Kind -eq 'measured' -and $r.Machines[0] -eq 'myia-po-2027') '92.184.113.10 = myia-po-2027 (one hole, one pool closed between readings)'
    $r = Find-MachineForAddress @(3, 3, 3, 0, 0, 0, 0, 0) $pgU
    Assert ($r.Kind -eq 'none') 'a stranger with a flat profile does not match po-2027'
    $r = Find-MachineForAddress @(0, 1, 0, 0, 0, 0, 0, 0) $pgS
    Assert ($r.Kind -eq 'too-few') 'one snapshot with one connection concludes nothing'
    $r = Find-MachineForAddress @(0, 4, 0, 0, 0, 0, 0, 0) $pgS
    Assert ($r.Kind -eq 'too-few') 'two snapshots conclude nothing'
    $r = Find-MachineForAddress @(0, 12, 12, 12, 0, 0, 0, 0) $pgS
    Assert ($r.Kind -eq 'none') '12,12,12 matches no machine (web2 is 4,4,4,2: 8 apart)'
    $r = Find-MachineForAddress @(1, 1, 1, 1, 1, 1, 0, 0) $pgS
    Assert ($r.Kind -eq 'none') 'a stranger holding a steady connection does not match (two holes in a row)'
    # Live run of 08:01-08:02Z: host 51.75.200.22 = [4,2,0,2,2,2,3,2] matched web2 exactly and web1
    # (2,1,0,1,1,1,1,0) under the tolerance (diffs of 2): the closest profile decides.
    $pgL = @{ 'myia-web1' = @(2, 1, 0, 1, 1, 1, 1, 0); 'myia-web2' = @(4, 2, 0, 2, 2, 2, 3, 2) }
    $r = Find-MachineForAddress @(4, 2, 0, 2, 2, 2, 3, 2) $pgL
    Assert ($r.Kind -eq 'measured' -and $r.Machines[0] -eq 'myia-web2') 'exact profile beats a loose match (live run 08:01Z)'
    # Live run of 2026-12-16 18:54Z (14 snapshots): 92.184.113.201, the third address of po-2027
    # in two days, read [0,0,6,6,8,8,2,0,0,6,6,6,0,0] against po-2027 [0,0,6,7,8,2,0,2,0,6,6,6,0,0]:
    # of 8 readings with a connection, 6 within 1, one hole, one 6 apart (the pool closed between
    # the host and the server readings). The first rule (any reading beyond 2 disqualifies) had
    # returned exit 1 twice that evening; one isolated off reading is overlap, not another profile.
    $pgV = @{ 'myia-po-2027' = @(0,0,6,7,8,2,0,2,0,6,6,6,0,0); 'myia-po-2026' = @(0,0,8,9,9,9,0,0,0,10,10,10,2,0) }
    $r = Find-MachineForAddress @(0,0,6,6,8,8,2,0,0,6,6,6,0,0) $pgV
    Assert ($r.Kind -eq 'measured' -and $r.Machines[0] -eq 'myia-po-2027') '92.184.113.201 = myia-po-2027 (live run 18:54Z: one hole, one reading 6 apart)'
    $pgW = @{ 'myia-po-2027' = @(6,6,6,6,6,6,6,6) }
    $r = Find-MachineForAddress @(6,9,6,6,6,6,6,6) $pgW
    Assert ($r.Kind -eq 'measured' -and $r.Machines[0] -eq 'myia-po-2027') 'one isolated reading 3 apart is tolerated from 6 snapshots on'
    $r = Find-MachineForAddress @(6,9,9,6,6,6,6,6) $pgW
    Assert ($r.Kind -eq 'none') 'two readings 3 apart in a row disqualify'
    $r = Find-MachineForAddress @(6,9,6,6,6,9,6,6) $pgW
    Assert ($r.Kind -eq 'none') 'two isolated readings 3 apart disqualify'
    $r = Find-MachineForAddress @(6,9,6,6) @{ 'myia-po-2027' = @(6,6,6,6) }
    Assert ($r.Kind -eq 'none') 'below 6 snapshots, one reading 3 apart still disqualifies'
    $pgT = @{}; foreach ($k in $pgS.Keys) { $pgT[$k] = $pgS[$k] }; $pgT['myia-web2-bis'] = @(0, 4, 4, 4, 2, 0, 0, 0)
    $r = Find-MachineForAddress $hostS['51.75.200.22'] $pgT
    Assert ($r.Kind -eq 'ambiguous' -and ($r.Machines -join ',') -eq 'myia-web2,myia-web2-bis') 'two machines with the same profile: ambiguous'
    # Live run of 2026-12-19 07:00-07:02Z (14 snapshots): web1 and web2 held the same number of
    # sessions in every snapshot (2, then 3, then 0), so 37.187.180.135 [2,0,0,0,1,3,3,3,0,0,0,0,2,2]
    # and 51.75.200.22 [2,0,0,0,3,3,3,3,0,0,0,2,2,2] each passed for both seats: address by address
    # both read ambiguous, and the run returned exit 1 twice that morning. The group counts as
    # many addresses as seats and neither seat is taken elsewhere: both are the group's.
    # 92.184.113.152 [7,7,8,9,4,3,3,4,4,9,9,9,8,8] stayed short of the rule against po-2027
    # (6 of 14 readings within 1, three more than 2 apart): read by hand that day, by elimination.
    $pgX = [ordered]@{
        'myia-ai-01'   = @(25,25,25,22,7,7,7,24,23,23,22,6,7,7)
        'myia-po-2023' = @(0,10,10,10,0,0,0,0,9,9,9,0,0,0)
        'myia-po-2024' = @(13,13,13,8,0,0,0,8,8,8,7,0,0,0)
        'myia-po-2025' = @(9,0,0,0,9,9,9,9,0,0,0,6,9,9)
        'myia-po-2026' = @(15,16,16,10,0,0,0,10,0,0,10,1,1,1)
        'myia-po-2027' = @(5,5,6,5,2,2,3,3,3,3,3,7,7,7)
        'myia-po-2028' = @(5,3,2,3,7,7,6,7,7,4,3,3,6,6)
        'myia-web1'    = @(2,0,0,0,3,3,3,3,0,0,0,2,2,2)
        'myia-web2'    = @(2,0,0,0,3,3,3,3,0,0,0,2,2,2)
    }
    $vx = @{}
    $vx['37.187.180.135'] = Find-MachineForAddress @(2,0,0,0,1,3,3,3,0,0,0,0,2,2) $pgX
    $vx['51.75.200.22']   = Find-MachineForAddress @(2,0,0,0,3,3,3,3,0,0,0,2,2,2) $pgX
    $vx['92.184.113.152'] = Find-MachineForAddress @(7,7,8,9,4,3,3,4,4,9,9,9,8,8) $pgX
    Assert ($vx['37.187.180.135'].Kind -eq 'ambiguous' -and $vx['51.75.200.22'].Kind -eq 'ambiguous') 'live run 07:00Z: both web addresses pass for web1 and web2'
    Assert ($vx['92.184.113.152'].Kind -eq 'none') 'live run 07:00Z: 92.184.113.152 stays short of the rule (po-2027 by elimination, read by hand)'
    $sx = Resolve-AddressGroups $vx
    Assert ($sx.ContainsKey('37.187.180.135') -and $sx.ContainsKey('51.75.200.22') -and -not $sx.ContainsKey('92.184.113.152')) 'two addresses for two seats with the same count, neither taken elsewhere: the group is settled'
    $vx2 = @{} + $vx
    $vx2['92.184.99.99'] = Find-MachineForAddress @(2,0,0,0,3,3,3,3,0,0,0,2,2,2) $pgX
    $sx = Resolve-AddressGroups $vx2
    Assert (-not $sx.ContainsKey('37.187.180.135') -and -not $sx.ContainsKey('51.75.200.22') -and -not $sx.ContainsKey('92.184.99.99')) 'three addresses for two seats: a stranger may be there, the ambiguity stays'
    $sx = Resolve-AddressGroups @{ '37.187.180.135' = $vx['37.187.180.135'] }
    Assert ($sx.Count -eq 0) 'a lone address for two seats stays ambiguous'
    $vx3 = @{ 'A' = $vx['37.187.180.135']; 'B' = $vx['51.75.200.22']; 'C' = [pscustomobject]@{ Kind = 'measured'; Machines = @('myia-web1'); Detail = '' } }
    $sx = Resolve-AddressGroups $vx3
    Assert ($sx.Count -eq 0) 'a seat of the group attributed elsewhere: a third address for two seats, the ambiguity stays'
    # Live run of 2026-12-19 18:59-19:00Z (8 snapshots): web1 and web2 at 2 sessions each, each
    # absent from one snapshot where 51.75.200.22 held 2, so the address tied between both (one
    # hole each, same distance) and the run returned exit 1. 37.187.180.135 read exactly web1
    # (3 snapshots at 2): web1 is taken, one address is left for one seat, web2's. The relaunch on
    # 14 snapshots read both addresses as measured (web1's pool went to 3 sessions).
    $pgY = [ordered]@{
        'myia-ai-01'   = @(27,26,24,8,9,10,28,27)
        'myia-po-2023' = @(7,5,4,4,2,5,5,8)
        'myia-po-2024' = @(6,4,4,3,5,5,7,6)
        'myia-po-2025' = @(2,0,0,9,9,11,11,2)
        'myia-po-2026' = @(11,11,10,2,2,4,11,12)
        'myia-po-2028' = @(2,1,4,4,6,7,5,2)
        'myia-web1'    = @(0,0,0,0,2,2,2,0)
        'myia-web2'    = @(0,0,0,2,2,2,0,0)
    }
    $vy = @{}
    $vy['37.187.180.135'] = Find-MachineForAddress @(0,0,0,0,2,2,2,0) $pgY
    $vy['51.75.200.22']   = Find-MachineForAddress @(0,0,0,2,2,2,2,0) $pgY
    Assert ($vy['37.187.180.135'].Kind -eq 'measured' -and $vy['37.187.180.135'].Machines[0] -eq 'myia-web1') 'live run 18:59Z: 37.187.180.135 = myia-web1 (measured)'
    Assert ($vy['51.75.200.22'].Kind -eq 'ambiguous' -and ($vy['51.75.200.22'].Machines -join ',') -eq 'myia-web1,myia-web2') 'live run 18:59Z: 51.75.200.22 ties between web1 and web2 (one hole each, same distance)'
    $sy = Resolve-AddressGroups $vy
    Assert ($sy.ContainsKey('51.75.200.22') -and ($sy['51.75.200.22'] -join ',') -eq 'myia-web2') 'one address for two seats, one of them measured on its own address: the address is the other seat''s'
    $vy2 = @{} + $vy
    $vy2['92.184.99.99'] = [pscustomobject]$vy['51.75.200.22']
    $sy = Resolve-AddressGroups $vy2
    Assert (-not $sy.ContainsKey('51.75.200.22') -and -not $sy.ContainsKey('92.184.99.99')) 'two tied addresses for two seats, one of them taken: a stranger may be there, the ambiguity stays'
    $x = Get-HostExcess @(7,7,8,9,4,3,3,4,4,9,9,9,8,8) @(5,5,6,5,2,2,3,3,3,3,3,7,7,7)
    Assert ($x.Over -eq 3 -and $x.Max -eq 6 -and $x.MaxRun -eq 2 -and $x.Mean -eq 2.2 -and $x.N -eq 14) 'excess: live run 07:00Z, 92.184.113.152 above po-2027 by 2.2 on average, 6 at most, 3 snapshots beyond 2'
    $x = Get-HostExcess @(0,0,0,0,2,2,2,0) @(0,0,0,0,2,2,2,0)
    Assert ($x.Over -eq 0 -and $x.Max -eq 0 -and $x.Mean -eq 0 -and $x.N -eq 3) 'excess: an address holding exactly its seat''s sessions reads 0'
    $x = Get-HostExcess @(0,0,0,2,2,2,2,0) @(0,0,0,2,2,2,0,0)
    Assert ($x.Over -eq 0 -and $x.Max -eq 2 -and $x.N -eq 4) 'excess: one pool closed between the readings reads 2 once, below the threshold'
    Assert ((Get-AddressClass '90.65.170.144' $site) -eq 'site') 'class: site address'
    Assert ((Get-AddressClass '10.1.2.3' $site) -eq 'privee') 'class: 10/8 private'
    Assert ((Get-AddressClass '172.16.5.6' $site) -eq 'privee') 'class: 172.16/12 private'
    Assert ((Get-AddressClass '172.32.0.1' $site) -eq 'publique') 'class: 172.32 public'
    Assert ((Get-AddressClass '192.168.1.12' $site) -eq 'privee') 'class: 192.168/16 private'
    Assert ((Get-AddressClass '::1' $site) -eq 'loopback') 'class: ::1 loopback'
    Assert ((Get-AddressClass 'fe80::1' $site) -eq 'privee') 'class: fe80:: link-local'
    Assert ((Get-AddressClass 'fd00::1' $site) -eq 'privee') 'class: fd00:: unique-local'
    Assert ((Get-AddressClass '2001:db8::1' $site) -eq 'publique') 'class: global IPv6 public'
    Assert ((Get-AddressClass '::ffff:192.168.0.54' $site) -eq 'privee') 'class: IPv4-mapped IPv6 private'
    Assert ((Get-AddressClass '51.75.200.22' $site) -eq 'publique') 'class: public IPv4'
    Write-Output "self-test: $pass pass, $fail fail"
    if ($fail -gt 0) { exit 1 }
    exit 0
}

# ---------------------------------------------------------------- live run
$site = @()
if ($PublicHost) {
    try {
        $site = @([System.Net.Dns]::GetHostAddresses($PublicHost) | ForEach-Object { $_.IPAddressToString })
    } catch {
        Write-Output "WARN: $PublicHost not resolved: the box's hairpin address will read as a stranger"
    }
}
$prefixSql = $FleetPrefix.Replace("'", "''")
$adminSql = $AdminRole.Replace("'", "''")
# The reader must see the sessions of every role. A role that is neither superuser nor member of
# pg_read_all_stats reads backend_type, state and client_addr of another role's session as NULL
# (measured 2026-12-27): the filter below would drop every seat-role session, silently.
$visibilitySql = "SELECT (SELECT rolsuper FROM pg_roles WHERE rolname = current_user) OR pg_has_role(current_user, 'pg_read_all_stats'::name, 'MEMBER')"
$visibility = docker exec $Container psql -U $AdminRole -d unified_store -t -A -c $visibilitySql 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Output "ERROR: psql failed through docker as $AdminRole (exit $LASTEXITCODE): $($visibility -join ' ')"
    exit 3
}
if ("$visibility".Trim() -ne 't') {
    Write-Output "ERROR: $AdminRole cannot read the sessions of other roles (neither superuser nor member of pg_read_all_stats): every seat-role session would be invisible. Read with the administration account (-AdminRole)."
    exit 3
}
# The administration account's own sessions over the local socket (the lane's queries, running beside
# this tool) are not "outside the role": over TCP, the same account without the prefix stays flagged.
# A member of store_fleet other than unified_store (a seat role) without the prefix is a NOTE like the
# fleet role's own unnamed sessions: since a seat switches to its role, the seat's dashboard reader
# connects under it (measured 2026-12-28: ~9.5 short unnamed connections a minute, no TLS). The role
# names the seat. to_regrole and coalesce keep a server without the group at the first behaviour
# (such a session stays a session outside the fleet).
$seatRoleSql = "coalesce(pg_has_role(usename, to_regrole('store_fleet'), 'MEMBER'), false) AND usename NOT IN ('unified_store', '$adminSql')"
$sql = @"
SELECT split_part(application_name, ':', 3) AS k, count(*) AS n FROM pg_stat_activity
 WHERE backend_type = 'client backend' AND pid <> pg_backend_pid() AND application_name LIKE '$prefixSql%' GROUP BY 1
UNION ALL
SELECT '*outside-name*', count(*) FROM pg_stat_activity
 WHERE backend_type = 'client backend' AND pid <> pg_backend_pid() AND coalesce(application_name, '') NOT LIKE '$prefixSql%' AND usename = 'unified_store'
UNION ALL
SELECT '*outside-seat*', count(*) FROM pg_stat_activity
 WHERE backend_type = 'client backend' AND pid <> pg_backend_pid() AND coalesce(application_name, '') NOT LIKE '$prefixSql%' AND $seatRoleSql
UNION ALL
SELECT '*outside-role*', count(*) FROM pg_stat_activity
 WHERE backend_type = 'client backend' AND pid <> pg_backend_pid() AND coalesce(application_name, '') NOT LIKE '$prefixSql%' AND usename <> 'unified_store'
   AND NOT (usename = '$adminSql' AND client_addr IS NULL)
   AND NOT ($seatRoleSql)
ORDER BY 1
"@

$hostSnapshots = @{}      # address -> int[]
$fleetSnapshots = @{}     # machine -> int[]
$outsideNameSeen = 0; $outsideRoleSeen = 0; $outsideSeatSeen = 0
Write-Output "=== 1. INSTANTANES APPARIES (port hôte $Port ‖ sessions par siège, cote serveur) ==="
for ($s = 0; $s -lt $Samples; $s++) {
    $h = @{}
    foreach ($c in (Get-NetTCPConnection -LocalPort $Port -State Established -ErrorAction SilentlyContinue)) {
        $h[$c.RemoteAddress] = 1 + [int]$h[$c.RemoteAddress]
    }
    $raw = docker exec $Container psql -U $AdminRole -d unified_store -t -A -F '|' -c $sql 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Output "ERROR: psql failed through docker (exit $LASTEXITCODE): $($raw -join ' ')"
        exit 3
    }
    $g = @{}; $outsideName = 0; $outsideRole = 0; $outsideSeat = 0
    foreach ($line in $raw) {
        $t = "$line".Trim()
        if ($t -notmatch '^([^|]+)\|(\d+)$') { continue }
        switch ($Matches[1]) {
            '*outside-name*' { $outsideName = [int]$Matches[2] }
            '*outside-seat*' { $outsideSeat = [int]$Matches[2] }
            '*outside-role*' { $outsideRole = [int]$Matches[2] }
            default          { $g[$Matches[1]] = [int]$Matches[2] }
        }
    }
    $stamp = [DateTimeOffset]::UtcNow.ToString('HH:mm:ss')
    $hostLine = ($h.Keys | Sort-Object | ForEach-Object { "$_=$($h[$_])" }) -join '  '
    $fleetLine = ($g.Keys | Sort-Object | ForEach-Object { "$_=$($g[$_])" }) -join '  '
    $hostSum = 0; foreach ($v in $h.Values) { $hostSum += $v }
    $fleetSum = 0; foreach ($v in $g.Values) { $fleetSum += $v }
    Write-Output ('{0}  hote    {1}   [{2}]' -f $stamp, $hostLine, $hostSum)
    Write-Output ('          serveur {0}   [{1}]  hors-nom={2} hors-role={3} hors-siege={4}' -f $fleetLine, $fleetSum, $outsideName, $outsideRole, $outsideSeat)
    $allHost = @(@($hostSnapshots.Keys) + @($h.Keys) | Sort-Object -Unique)
    foreach ($a in $allHost) {
        if (-not $hostSnapshots.ContainsKey($a)) { $hostSnapshots[$a] = @() }
        while (@($hostSnapshots[$a]).Count -lt $s) { $hostSnapshots[$a] = @($hostSnapshots[$a]) + 0 }
        $v = 0; if ($h.ContainsKey($a)) { $v = [int]$h[$a] }
        $hostSnapshots[$a] = @($hostSnapshots[$a]) + $v
    }
    $allFleet = @(@($fleetSnapshots.Keys) + @($g.Keys) | Sort-Object -Unique)
    foreach ($m in $allFleet) {
        if (-not $fleetSnapshots.ContainsKey($m)) { $fleetSnapshots[$m] = @() }
        while (@($fleetSnapshots[$m]).Count -lt $s) { $fleetSnapshots[$m] = @($fleetSnapshots[$m]) + 0 }
        $v = 0; if ($g.ContainsKey($m)) { $v = [int]$g[$m] }
        $fleetSnapshots[$m] = @($fleetSnapshots[$m]) + $v
    }
    if ($outsideName -gt $outsideNameSeen) { $outsideNameSeen = $outsideName }
    if ($outsideRole -gt $outsideRoleSeen) { $outsideRoleSeen = $outsideRole }
    if ($outsideSeat -gt $outsideSeatSeen) { $outsideSeatSeen = $outsideSeat }
    if ($s -lt ($Samples - 1)) { Start-Sleep -Seconds $IntervalSeconds }
}

Write-Output '=== 2. ADRESSES DES PAIRS ==='
if ($site.Count -gt 0) { Write-Output "adresse du site ($PublicHost) : $($site -join ', ') — les sieges du reseau local arrivent avec elle (NAT miroir de la box)" }
$verdicts = @{}      # public address -> Find-MachineForAddress result
foreach ($a in $hostSnapshots.Keys) {
    if ((Get-AddressClass $a $site) -eq 'publique') { $verdicts[$a] = Find-MachineForAddress $hostSnapshots[$a] $fleetSnapshots }
}
$settled = Resolve-AddressGroups $verdicts
$unattributed = 0
$excessNotes = @()
foreach ($a in ($hostSnapshots.Keys | Sort-Object)) {
    $class = Get-AddressClass $a $site
    $vector = $hostSnapshots[$a] -join ','
    if ($class -ne 'publique') {
        $label = @{ site = 'site (non jugee)'; loopback = 'loopback (non jugee)'; privee = 'privee (non jugee)'; inconnue = 'INCONNUE' }[$class]
        Write-Output ('{0,-18} {1,-22} [{2}]' -f $a, $label, $vector)
        if ($class -eq 'inconnue') { $unattributed++ }
        continue
    }
    $r = $verdicts[$a]
    $attributed = ($r.Kind -eq 'measured')
    $excessText = ''
    if ($r.Kind -eq 'measured') {
        $x = Get-HostExcess $hostSnapshots[$a] $fleetSnapshots[$r.Machines[0]]
        $excessText = '   exces hote-serveur : ' + $x.Over + '/' + $x.N + ' a plus de 2, max ' + $x.Max + ', moyenne ' + $x.Mean
        if ($x.Over -ge 2) { $excessNotes += "$a = $($r.Machines[0]) : $($x.Over)/$($x.N) instantanes a plus de 2, max $($x.Max), moyenne $($x.Mean)" }
    }
    if ($r.Kind -eq 'ambiguous' -and $settled.ContainsKey($a)) {
        $attributed = $true
        if (@($settled[$a]).Count -eq 1) {
            $others = @($r.Machines | Where-Object { @($settled[$a]) -notcontains $_ })
            $verdict = "attribuee (mesure, par elimination) = $(@($settled[$a])[0]) — $($others -join ' | ') mesuree sur une autre adresse"
        } else {
            $verdict = "attribuee (mesure, ensemble) = $($r.Machines -join ' | ') — memes comptes, non departageables"
        }
    } else {
        switch ($r.Kind) {
            'measured'  { $verdict = "attribuee (mesure) = $($r.Machines[0])" }
            'ambiguous' { $verdict = "AMBIGUE = $($r.Machines -join ' / ')" }
            'too-few'   { $verdict = "NON ATTRIBUEE (vue trop peu : $($r.Detail))" }
            default     { $verdict = "NON ATTRIBUEE ($($r.Detail))" }
        }
    }
    if (-not $attributed) { $unattributed++ }
    Write-Output ('{0,-18} publique               {1}   [{2}]{3}' -f $a, $verdict, $vector, $excessText)
}

Write-Output '=== 3. SESSIONS SANS PREFIXE FLOTTE ==='
if ($outsideRoleSeen -gt 0) {
    Write-Output "HORS ROLE : $outsideRoleSeen session(s) d'un role hors flotte (ni unified_store ni membre de store_fleet), sans prefixe (sessions locales du compte $AdminRole non comptees) — details :"
    $detailSql = @"
SELECT usename||' | '||coalesce(host(client_addr),'local')||' | '||coalesce(state,'?')||' | '||to_char(backend_start AT TIME ZONE 'UTC','HH24:MI:SS')||'Z'
  FROM pg_stat_activity
 WHERE backend_type = 'client backend' AND pid <> pg_backend_pid() AND coalesce(application_name, '') NOT LIKE '$prefixSql%' AND usename <> 'unified_store'
   AND NOT (usename = '$adminSql' AND client_addr IS NULL)
   AND NOT ($seatRoleSql)
 ORDER BY backend_start
"@
    docker exec $Container psql -U $AdminRole -d unified_store -t -A -c $detailSql 2>&1 | ForEach-Object { '  ' + "$_".Trim() }
} else {
    Write-Output 'aucune session d''un autre role sans prefixe'
}
if ($outsideSeatSeen -gt 0) {
    Write-Output "hors siege : $outsideSeatSeen session(s) au plus d'un role membre de store_fleet (role de siege) sans application_name — details :"
    $seatSql = @"
SELECT usename||' | '||coalesce(host(client_addr),'local')||' | '||coalesce(state,'?')||' | '||to_char(backend_start AT TIME ZONE 'UTC','HH24:MI:SS')||'Z'
  FROM pg_stat_activity
 WHERE backend_type = 'client backend' AND pid <> pg_backend_pid() AND coalesce(application_name, '') NOT LIKE '$prefixSql%' AND $seatRoleSql
 ORDER BY backend_start
"@
    docker exec $Container psql -U $AdminRole -d unified_store -t -A -c $seatSql 2>&1 | ForEach-Object { '  ' + "$_".Trim() }
    Write-Output '           (lecteur de tableaux de bord du siege passe sous son role depuis sa bascule — meme lecture que le hors-nom des autres sieges ; note, pas une alerte)'
}
if ($outsideNameSeen -gt 0) {
    Write-Output "hors nom : $outsideNameSeen session(s) au plus du role unified_store sans application_name (mesure 15/12 : lectures roosync_dashboards de courte duree via la passerelle — note, pas une alerte)"
} else {
    Write-Output 'hors nom : aucune'
}

Write-Output '=== 4. VERDICT ==='
if ($outsideRoleSeen -gt 0) {
    Write-Output "exit 2 : $outsideRoleSeen session(s) client d'un role hors flotte sans prefixe '$FleetPrefix' (voir 3)"
    exit 2
}
foreach ($note in $excessNotes) {
    Write-Output "note : $note — des connexions etablies qui ne sont pas des sessions du siege ; a lire avec les could not accept SSL connection du journal serveur, memes minutes"
}
if ($unattributed -gt 0) {
    Write-Output "exit 1 : $unattributed adresse(s) publique(s) non attribuee(s) (voir 2) — relancer avec -Samples 14 avant de conclure"
    exit 1
}
Write-Output 'exit 0 : toute adresse publique est attribuee (a un siege, ou a un ensemble de sieges aux memes comptes), aucune session etrangere par le role'
exit 0
