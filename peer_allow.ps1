# peer_allow.ps1 -- TEMPORARY exception in 'runner-isolate-in' so ONE other runner (peer) can reach THIS runner
# on ONE TCP port (e.g. to copy a large file runner-to-runner without passing through the code machine).
# Public repo: no IPs inside; pass them as arguments. Run as admin (SSH from the code machine is admin).
#   Open : powershell -ExecutionPolicy Bypass -File peer_allow.ps1 -PeerIP 26.x.x.x -Port 18765 -ExpireHours 12
#   Close: powershell -ExecutionPolicy Bypass -File peer_allow.ps1 -Remove
# What it does:
#   - 'runner-isolate-in' = block 26.0.0.0/8 except the code machine AND the peer(s)
#   - rule 'runner-peer-in' = allow TCP <Port> only from the peer(s) (deleted by -Remove)
#   - writes the same ranges into every watchdog script, so the watchdog keeps (does not revert) the exception
#   - -ExpireHours: SYSTEM task 'RunnerPeerExpire' runs -Remove at that time (safety: never left open)
#   - the code machine IP is read from 'sshd-radmin' and is ALWAYS excluded from the block (no lock-out)

param(
    [string[]]$PeerIP = @(),
    [int]$Port = 0,
    [double]$ExpireHours = 12,
    [switch]$Remove
)

$ErrorActionPreference = "Stop"
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
if (-not (New-Object Security.Principal.WindowsPrincipal $id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "Run as administrator."; exit 1
}

function IpToU([string]$ip) { $b = [System.Net.IPAddress]::Parse($ip).GetAddressBytes(); [Array]::Reverse($b); [BitConverter]::ToUInt32($b, 0) }
function UToIp([uint32]$u) { $b = [BitConverter]::GetBytes($u); [Array]::Reverse($b); (New-Object System.Net.IPAddress (, $b)).ToString() }

$rr = Get-NetFirewallRule -Name "sshd-radmin" -ErrorAction SilentlyContinue
if (-not $rr) { Write-Host "No 'sshd-radmin' rule: run setup_runner.ps1 first."; exit 1 }
$CodeIP = (($rr | Get-NetFirewallAddressFilter).RemoteAddress | Select-Object -First 1)
if (-not $CodeIP -or $CodeIP -notlike "26.*") { Write-Host "Cannot read the code machine IP from sshd-radmin."; exit 1 }

if ($Remove) { $PeerIP = @() }
foreach ($p in $PeerIP) {
    [void][System.Net.IPAddress]::Parse($p)
    if ($p -notlike "26.*") { Write-Host "Peer must be a Radmin IP (26.x) -- got $p"; exit 1 }
    if ($p -eq $CodeIP) { Write-Host "Peer equals the code machine IP."; exit 1 }
}
if (-not $Remove -and ($PeerIP.Count -eq 0 -or $Port -le 0)) { Write-Host "Give -PeerIP and -Port, or -Remove."; exit 1 }

# ranges = 26.0.0.0-26.255.255.255 minus {code, peers}
$lo = IpToU "26.0.0.0"; $hi = IpToU "26.255.255.255"
$holes = @($CodeIP) + $PeerIP | ForEach-Object { IpToU $_ } | Sort-Object -Unique
$ranges = @(); $start = $lo
foreach ($h in $holes) {
    if ($h -gt $start) { $ranges += ((UToIp $start) + "-" + (UToIp ($h - 1))) }
    $start = $h + 1
}
if ($start -le $hi) { $ranges += ((UToIp $start) + "-" + (UToIp $hi)) }

# safety: the code machine must not be inside any block range
$cu = IpToU $CodeIP
foreach ($r in $ranges) {
    $a, $b = $r.Split("-")
    if ($cu -ge (IpToU $a) -and $cu -le (IpToU $b)) { Write-Host "BUG: code IP inside a block range, abort."; exit 1 }
}

# watchdog scripts (both tasks) carry the ranges -> update them first, or they revert the rule
$files = Get-ScheduledTask | Where-Object { $_.TaskName -like "*Watchdog*" } | ForEach-Object { $_.Actions } |
    ForEach-Object { if ($_.Arguments -match '-File\s+"([^"]+)"') { $Matches[1] } } | Sort-Object -Unique
foreach ($f in $files) {
    if (Test-Path $f) {
        $c = Get-Content $f
        if (-not ($c -match "^\`$iso = @\(.*\)$")) { Write-Host "No `$iso line in $f -- abort (nothing changed in firewall)."; exit 1 }
        $c = $c -replace "^\`$iso = @\(.*\)$", ("`$iso = @('" + ($ranges -join "','") + "')")
        Set-Content -Path $f -Value $c -Encoding ascii -Force
        Write-Host "watchdog updated: $f"
    }
}

$iso = Get-NetFirewallRule -Name "runner-isolate-in" -ErrorAction SilentlyContinue
if ($iso) { $iso | Set-NetFirewallRule -RemoteAddress $ranges -Action Block -Direction Inbound -Enabled True }
else {
    New-NetFirewallRule -Name "runner-isolate-in" -DisplayName "runner-isolate-in" -Direction Inbound -Action Block `
        -RemoteAddress $ranges -Profile Any | Out-Null
}

$peerRule = Get-NetFirewallRule -Name "runner-peer-in" -ErrorAction SilentlyContinue
if ($peerRule) { Remove-NetFirewallRule -Name "runner-peer-in" }
$taskName = "RunnerPeerExpire"
if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false }

if (-not $Remove) {
    New-NetFirewallRule -Name "runner-peer-in" -DisplayName "runner-peer-in (temporary)" -Direction Inbound `
        -Protocol TCP -LocalPort $Port -RemoteAddress $PeerIP -Action Allow -Profile Any | Out-Null
    # keep a copy of this script outside the download folder for the expiry task
    $keep = Join-Path $env:ProgramData "RunnerGuard\peer_allow.ps1"
    New-Item -ItemType Directory -Force -Path (Split-Path $keep) | Out-Null
    if ($PSCommandPath -ne $keep) { Copy-Item -Force $PSCommandPath $keep }
    $at = (Get-Date).AddHours($ExpireHours)
    $act = New-ScheduledTaskAction -Execute "powershell.exe" -Argument ("-NoProfile -ExecutionPolicy Bypass -File `"" + $keep + "`" -Remove")
    $trg = New-ScheduledTaskTrigger -Once -At $at
    $pr = New-ScheduledTaskPrincipal -UserId "SYSTEM" -RunLevel Highest
    Register-ScheduledTask -TaskName $taskName -Action $act -Trigger $trg -Principal $pr | Out-Null
    Write-Host ("expiry task at {0}" -f $at.ToString("s"))
}

$a = ((Get-NetFirewallRule -Name "runner-isolate-in") | Get-NetFirewallAddressFilter).RemoteAddress -join ","
Write-Host "code machine      : $CodeIP"
Write-Host "runner-isolate-in : $a"
if ($Remove) {
    $keep = Join-Path $env:ProgramData "RunnerGuard\peer_allow.ps1"
    if ((Test-Path $keep) -and $PSCommandPath -ne $keep) { Remove-Item -Force $keep }
    Write-Host "=== PEER_CLOSED ==="
} else { Write-Host ("=== PEER_OPEN peer={0} port={1} ===" -f ($PeerIP -join ","), $Port) }
exit 0
