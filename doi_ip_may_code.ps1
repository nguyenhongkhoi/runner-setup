# doi_ip_may_code.ps1 -- the code machine got a NEW Radmin IP: update the firewall of THIS runner.
# Run on EACH runner via AnyDesk (SSH from the new IP is blocked until this is done), admin PowerShell:
#   powershell -ExecutionPolicy Bypass -File "<folder>\doi_ip_may_code.ps1" -NewIP 26.x.x.x
# Updates: 'sshd-radmin' (TCP 22 allow) -> only NewIP; 'runner-isolate-in' (block Radmin range) -> all of
# 26.0.0.0/8 except NewIP. Then the AI must update the IP in: global CLAUDE.md, MAY_CHAY.md,
# setup_runner.ps1 (default -CodeIP) and ssh_setup.txt (repo).

param([Parameter(Mandatory = $true)][string]$NewIP)

$ErrorActionPreference = "Stop"
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
if (-not (New-Object Security.Principal.WindowsPrincipal $id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "Run this in an ADMINISTRATOR PowerShell."; exit 1
}
[void][System.Net.IPAddress]::Parse($NewIP)
if ($NewIP -notlike "26.*") { Write-Host "Radmin IPs start with 26. -- got $NewIP"; exit 1 }

function IpToU([string]$ip) { $b = [System.Net.IPAddress]::Parse($ip).GetAddressBytes(); [Array]::Reverse($b); [BitConverter]::ToUInt32($b, 0) }
function UToIp([uint32]$u) { $b = [BitConverter]::GetBytes($u); [Array]::Reverse($b); (New-Object System.Net.IPAddress (, $b)).ToString() }
$cu = IpToU $NewIP
$ranges = @(("26.0.0.0-" + (UToIp ($cu - 1))), ((UToIp ($cu + 1)) + "-26.255.255.255"))

# the watchdog (v2) re-applies the firewall with the IP written inside it -> update it too, or it reverts the change
Get-ScheduledTask | Where-Object { $_.TaskName -like "*Watchdog*" } | ForEach-Object { $_.Actions } |
    ForEach-Object { if ($_.Arguments -match '-File\s+"([^"]+)"') { $Matches[1] } } | Sort-Object -Unique | ForEach-Object {
        if (Test-Path $_) {
            $c = Get-Content $_
            $c = $c -replace "^\`$code = '.*'$", ("`$code = '" + $NewIP + "'")
            $c = $c -replace "^\`$iso = @\(.*\)$", ("`$iso = @('" + ($ranges -join "','") + "')")
            Set-Content -Path $_ -Value $c -Encoding ascii
            Write-Host "watchdog updated: $_"
        }
    }

$r = Get-NetFirewallRule -Name "sshd-radmin" -ErrorAction SilentlyContinue
if ($r) { Set-NetFirewallRule -Name "sshd-radmin" -RemoteAddress $NewIP -Enabled True }
else {
    New-NetFirewallRule -Name "sshd-radmin" -DisplayName "SSH from code machine (Radmin)" -Direction Inbound `
        -Protocol TCP -LocalPort 22 -RemoteAddress $NewIP -Action Allow | Out-Null
}
$iso = Get-NetFirewallRule -Name "runner-isolate-in" -ErrorAction SilentlyContinue
if (-not $iso) { $iso = Get-NetFirewallRule -DisplayName "runner-isolate-in" -ErrorAction SilentlyContinue | Select-Object -First 1 }
if ($iso) { $iso | Set-NetFirewallRule -RemoteAddress $ranges -Action Block -Direction Inbound -Enabled True }
else {
    New-NetFirewallRule -Name "runner-isolate-in" -DisplayName "runner-isolate-in" -Direction Inbound -Action Block `
        -RemoteAddress $ranges -Profile Any | Out-Null
}

$a1 = (Get-NetFirewallRule -Name "sshd-radmin" | Get-NetFirewallAddressFilter).RemoteAddress -join ","
$iso = Get-NetFirewallRule -Name "runner-isolate-in" -ErrorAction SilentlyContinue
if (-not $iso) { $iso = Get-NetFirewallRule -DisplayName "runner-isolate-in" | Select-Object -First 1 }
$a2 = ($iso | Get-NetFirewallAddressFilter).RemoteAddress -join ","
Write-Host "sshd-radmin     : $a1"
Write-Host "runner-isolate-in : $a2"
if ($a1 -eq $NewIP -and $a2 -eq ($ranges -join ",")) { Write-Host "=== OK: tell the AI the new code-machine IP is $NewIP ==="; exit 0 }
Write-Host "=== MISMATCH, check the rules above ==="; exit 1
