# setup_runner.ps1 -- one-shot setup of a runner machine that the code machine controls over SSH (Radmin VPN).
# Public repo: no IPs or user names inside. The code machine IP is passed with -CodeIP on the first install;
# later runs (and -Check) read it from the existing 'sshd-radmin' firewall rule.
#
# QUICK START on a new machine (admin PowerShell, Radmin VPN installed and joined to your network):
#   $z = "$env:TEMP\rs.zip"; Invoke-WebRequest https://github.com/nguyenhongkhoi/runner-setup/archive/refs/heads/main.zip -OutFile $z
#   Expand-Archive $z "$env:TEMP\rs" -Force
#   powershell -ExecutionPolicy Bypass -File "$env:TEMP\rs\runner-setup-main\setup_runner.ps1" -CodeIP <code machine Radmin IP>
#   -> send the SUMMARY block to the AI; after the AI logs in with the key, run again with -PasswordOff.
#   Options: -WorkDir F:\workspaceq (default: \workspaceq on the non-C drive with most free space), -Check (verify only).
#
# What it does (idempotent, safe to re-run):
#   a) folder <workspaceq> (+ _watchdog, logs, .cache, .tmp)
#   b) OpenSSH server: installed, Automatic, running, restart-on-failure, DefaultShell = cmd /c by default
#      (-LoginShell powershell to use PowerShell instead). cmd avoids loading a slow/broken login profile
#      (e.g. an Anaconda hook that prints ParserError and adds seconds to every SSH login).
#   c) code machine public key in administrators_authorized_keys (+ user authorized_keys), correct ACL
#   d) firewall: 'sshd-radmin' = TCP 22 only from the code machine;
#      'runner-isolate-in' = block ALL inbound from Radmin range 26.0.0.0/8 EXCEPT the code machine
#   e) Radmin: service Automatic + restart-on-failure; file backup; deny-delete for ordinary users;
#      cached MSI + golden registry copy (identity, IP, joined network) for a full silent reinstall
#   f) self-healing watchdog: 2 SYSTEM tasks (RunnerWatchdog from <workspaceq>, RunnerWatchdogB from the hidden
#      mirror C:\ProgramData\RunnerGuard), at boot + every 3 min, 90 s apart, each re-registers the other.
#      Repairs: Radmin uninstalled (silent MSI reinstall + registry) / files / service; OpenSSH removed / sshd
#      service deleted; services Disabled or stopped; firewall rules deleted/disabled/changed; code key removed;
#      sshd_config changed (golden copy); backup folders deleted (the two copies restore each other)
#   g) no sleep / hibernate on AC power
#   i) hide Radmin: remove the RadminVPN autostart (Run key, backup in <workspaceq>\_setup) + close the tray GUI
#   h) (-PasswordOff) PasswordAuthentication no  (backup <workspaceq>\sshd_config.bak)
#   j) golden sshd_config + mirror of all backups
# It does NOT install Python, CUDA, drivers or change user accounts.

param(
    [string]$WorkDir = "",
    [string]$CodeIP = "",
    [switch]$PasswordOff,
    [ValidateSet('cmd','powershell')]
    [string]$LoginShell = "cmd",
    [switch]$Check
)

$ErrorActionPreference = "Stop"
if ($CodeIP -eq "") {
    $rr = Get-NetFirewallRule -Name "sshd-radmin" -ErrorAction SilentlyContinue
    if ($rr) { $CodeIP = (($rr | Get-NetFirewallAddressFilter).RemoteAddress | Select-Object -First 1) }
    if (-not $CodeIP -or $CodeIP -notlike "26.*") { Write-Host "First install: pass -CodeIP <Radmin IP of the code machine> (26.x.x.x)."; exit 1 }
}
$PubKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAID9pYaH9EnmjPiWMz9VmssgPJEr/0emUBc2KVhQW6SN8 code-machine-to-run4090"
$RadDir = "C:\Program Files (x86)\Radmin VPN"
$RadExe = Join-Path $RadDir "RvControlSvc.exe"
$AdminKeys = "C:\ProgramData\ssh\administrators_authorized_keys"
$SshdCfg = "C:\ProgramData\ssh\sshd_config"
$TaskName = "RunnerWatchdog"
$script:fails = 0

function Say([string]$m) { Write-Host $m }
function Res([bool]$ok, [string]$name, [string]$val = "") {
    $tag = if ($ok) { "PASS" } else { "FAIL" }
    if (-not $ok) { $script:fails++ }
    Write-Host ("{0}  {1}  {2}" -f $tag, $name, $val)
}

# ---------------------------------------------------------------- admin check
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$isAdmin = (New-Object Security.Principal.WindowsPrincipal $id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Say "Run this in an ADMINISTRATOR PowerShell."; exit 1 }

# ---------------------------------------------------------------- workspaceq folder
if ($WorkDir -eq "") {
    $existing = Get-PSDrive -PSProvider FileSystem | Where-Object { Test-Path ($_.Root + "workspaceq") } |
                Select-Object -First 1
    if ($existing) {
        $WorkDir = $existing.Root + "workspaceq"
    } else {
        $d = Get-CimInstance Win32_LogicalDisk -Filter "DriveType=3" | Where-Object { $_.DeviceID -ne "C:" } |
             Sort-Object FreeSpace -Descending | Select-Object -First 1
        if (-not $d) { $d = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='C:'" }
        $WorkDir = $d.DeviceID + "\workspaceq"
    }
}
$Backup = Join-Path $WorkDir "radmin_backup"
$WdDir = Join-Path $WorkDir "_watchdog"
$WdFile = Join-Path $WdDir "radmin_watchdog.ps1"

function IpToU([string]$ip) { $b = [System.Net.IPAddress]::Parse($ip).GetAddressBytes(); [Array]::Reverse($b); [BitConverter]::ToUInt32($b, 0) }
function UToIp([uint32]$u) { $b = [BitConverter]::GetBytes($u); [Array]::Reverse($b); (New-Object System.Net.IPAddress (, $b)).ToString() }
$cu = IpToU $CodeIP
$IsoRanges = @(("26.0.0.0-" + (UToIp ($cu - 1))), ((UToIp ($cu + 1)) + "-26.255.255.255"))

function Get-IsoRule {
    $r = Get-NetFirewallRule -Name "runner-isolate-in" -ErrorAction SilentlyContinue
    if (-not $r) { $r = Get-NetFirewallRule -DisplayName "runner-isolate-in" -ErrorAction SilentlyContinue | Select-Object -First 1 }
    return $r
}

$WdText = @'
$ErrorActionPreference = 'SilentlyContinue'
# Hai noi luu: thu muc lam viec + ban sao an C:\ProgramData\RunnerGuard. Mat ben nao thi chep lai tu ben con.
$roots = @('__WORKDIR__', '__MIRROR__')
function Pick([string]$rel) { foreach ($r in $roots) { $p = Join-Path $r $rel; if (Test-Path $p) { return $p } }; return (Join-Path $roots[0] $rel) }
function Log([string]$m) {
    foreach ($r in $roots) {
        if (Test-Path $r) { $d = Join-Path $r 'logs'; New-Item -ItemType Directory -Force $d | Out-Null
            Add-Content (Join-Path $d 'watchdog_events.txt') ((Get-Date -Format s) + ' ' + $m); return }
    }
}
foreach ($it in '_watchdog', 'radmin_backup', 'radmin_installer', 'sshd_backup') {
    $a = Join-Path $roots[0] $it; $b = Join-Path $roots[1] $it
    $aok = Test-Path (Join-Path $a '*'); $bok = Test-Path (Join-Path $b '*')
    if ($bok -and -not $aok) { robocopy $b $a /E /COPY:DAT /NFL /NDL /NJH /NJS /NP /R:1 /W:1 | Out-Null; Log "restored $a from $b" }
    elseif ($aok -and -not $bok) {
        robocopy $a $b /E /COPY:DAT /NFL /NDL /NJH /NJS /NP /R:1 /W:1 | Out-Null; Log "restored $b from $a"
        attrib +h +s $roots[1] | Out-Null
    }
}
$dir    = 'C:\Program Files (x86)\Radmin VPN'
$backup = Pick 'radmin_backup'
$exe    = Join-Path $dir 'RvControlSvc.exe'
# 0) Radmin bi GO HAN (uninstaller: mat ca card mang ao / registry) -> cai im lang tu MSI, nap lai registry goc
$msi    = Pick 'radmin_installer\RadminVPN.msi'
$golden = Pick 'radmin_installer\radmin_golden.reg'
$nic = Get-PnpDevice -Class Net -ErrorAction SilentlyContinue | Where-Object { $_.FriendlyName -match 'Radmin' -and $_.Present }
$regOk = Test-Path 'HKLM:\SOFTWARE\WOW6432Node\Famatech\RadminVPN\1.0'
if ((Test-Path $msi) -and ((-not $nic) -or (-not $regOk) -or (-not (Get-Service RvControlSvc -ErrorAction SilentlyContinue) -and -not (Test-Path $exe)))) {
    Log ("Radmin missing (nic=" + [bool]$nic + " reg=" + $regOk + ") -> msiexec reinstall from $msi")
    # leftovers (files restored by step a, deny-delete ACL) make msiexec fail with 1321 -> clean the folder first
    if (Test-Path $dir) { icacls $dir /reset /T /C /Q | Out-Null; Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue }
    $p = Start-Process msiexec.exe -ArgumentList "/i `"$msi`" /qn /norestart /l*v `"$env:windir\Temp\rv_msi_reinstall.txt`"" -Wait -PassThru
    $rc = 'n/a'
    if ((Test-Path $golden) -and $p.ExitCode -eq 0) {
        Stop-Service RvControlSvc -Force -ErrorAction SilentlyContinue
        $tmp = Join-Path $env:windir 'Temp\rv_golden.reg'
        Copy-Item -Force $golden $tmp
        reg.exe import $tmp | Out-Null; $rc = $LASTEXITCODE
        Remove-Item $tmp -ErrorAction SilentlyContinue
    }
    Log ("msiexec exit=" + $p.ExitCode + " reg import exit=" + $rc)
    icacls $dir /deny '*S-1-5-32-545:(OI)(CI)(DE,DC)' | Out-Null
    foreach ($rk in 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run', 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run') {
        if ((Get-ItemProperty $rk -ErrorAction SilentlyContinue).RadminVPN) { Remove-ItemProperty $rk -Name RadminVPN }
    }
    Get-Process RvRvpnGui -ErrorAction SilentlyContinue | Stop-Process -Force
    Set-Service RvControlSvc -StartupType Automatic
    sc.exe failure RvControlSvc reset= 86400 actions= restart/5000/restart/5000/restart/5000 | Out-Null
    Start-Service RvControlSvc
    Log ("reinstall done, svc=" + (Get-Service RvControlSvc).Status)
}
# a) Thu muc / file bi xoa -> chep lai tu backup (chi khi card mang Radmin con; go han thi buoc 0 lo)
$nic = Get-PnpDevice -Class Net -ErrorAction SilentlyContinue | Where-Object { $_.FriendlyName -match 'Radmin' -and $_.Present }
if ($nic -and (Test-Path $backup) -and (-not (Test-Path $exe))) {
    New-Item -ItemType Directory -Force $dir | Out-Null
    robocopy $backup $dir /E /NFL /NDL /NJH /NJS /NP /R:1 /W:1 | Out-Null
}
# b) Service bi xoa -> tao lai
$svc = Get-Service RvControlSvc -ErrorAction SilentlyContinue
if (-not $svc -and (Test-Path $exe)) {
    sc.exe create RvControlSvc binPath= "`"$exe`" /service" start= auto DisplayName= "Radmin VPN Control Service" | Out-Null
    sc.exe failure RvControlSvc reset= 86400 actions= restart/5000/restart/5000/restart/5000 | Out-Null
    $svc = Get-Service RvControlSvc -ErrorAction SilentlyContinue
}
# c) Bi dat Disabled -> dua ve Automatic; dang tat -> bat
# d) OpenSSH bi go / service sshd bi xoa -> chep lai tu backup, tao lai service
$sshBak = Pick 'sshd_backup'
$sshExe = 'C:\Windows\System32\OpenSSH\sshd.exe'
if ((Test-Path "$sshBak\OpenSSH") -and (-not (Test-Path $sshExe))) {
    New-Item -ItemType Directory -Force 'C:\Windows\System32\OpenSSH' | Out-Null
    robocopy "$sshBak\OpenSSH" 'C:\Windows\System32\OpenSSH' /E /NFL /NDL /NJH /NJS /NP /R:1 /W:1 | Out-Null
}
if ((Test-Path "$sshBak\ProgramData_ssh") -and (-not (Test-Path 'C:\ProgramData\ssh\sshd_config'))) {
    robocopy "$sshBak\ProgramData_ssh" 'C:\ProgramData\ssh' /E /COPY:DATS /NFL /NDL /NJH /NJS /NP /R:1 /W:1 | Out-Null
}
if (-not (Get-Service sshd -ErrorAction SilentlyContinue) -and (Test-Path $sshExe)) {
    sc.exe create sshd binPath= "`"$sshExe`"" start= auto obj= LocalSystem DisplayName= "OpenSSH SSH Server" | Out-Null
    sc.exe failure sshd reset= 86400 actions= restart/5000/restart/5000/restart/5000 | Out-Null
}
# d2) sshd_config bi sua khac ban goc -> chep lai ban goc, khoi dong lai sshd
$sc = 'C:\ProgramData\ssh\sshd_config'
$scGold = Pick 'sshd_backup\sshd_config.golden'
if ((Test-Path $scGold) -and (Test-Path $sc) -and ((Get-FileHash $sc).Hash -ne (Get-FileHash $scGold).Hash)) {
    Copy-Item -Force $scGold $sc
    Restart-Service sshd -Force
    Log 'sshd_config differed from golden -> restored, sshd restarted'
}
# e) Disabled -> Automatic; dang tat -> bat
foreach ($n in 'RvControlSvc','sshd') {
    $s = Get-Service $n -ErrorAction SilentlyContinue
    if ($s) {
        if ((Get-CimInstance Win32_Service -Filter "Name='$n'").StartMode -eq 'Disabled') { Set-Service $n -StartupType Automatic }
        if ($s.Status -ne 'Running') { Start-Service $n }
    }
}
# f) Tuong lua bi xoa / tat / sua -> tao lai
$code = '__CODEIP__'
$iso = @(__ISO__)
$r = Get-NetFirewallRule -Name 'sshd-radmin' -ErrorAction SilentlyContinue
if (-not $r) {
    New-NetFirewallRule -Name 'sshd-radmin' -DisplayName 'SSH from code machine (Radmin)' -Direction Inbound -Protocol TCP -LocalPort 22 -RemoteAddress $code -Action Allow | Out-Null
} elseif ($r.Enabled -ne 'True' -or (($r | Get-NetFirewallAddressFilter).RemoteAddress -join ',') -ne $code) {
    Set-NetFirewallRule -Name 'sshd-radmin' -RemoteAddress $code -Action Allow -Enabled True
}
$r = Get-NetFirewallRule -Name 'runner-isolate-in' -ErrorAction SilentlyContinue
if (-not $r) {
    New-NetFirewallRule -Name 'runner-isolate-in' -DisplayName 'runner-isolate-in' -Direction Inbound -Action Block -RemoteAddress $iso -Profile Any | Out-Null
} elseif ($r.Enabled -ne 'True' -or $r.Action -ne 'Block' -or (($r | Get-NetFirewallAddressFilter).RemoteAddress -join ',') -ne ($iso -join ',')) {
    Set-NetFirewallRule -Name 'runner-isolate-in' -Enabled True -Action Block -RemoteAddress $iso
}
# g) Key may code bi xoa -> them lai
$ak = 'C:\ProgramData\ssh\administrators_authorized_keys'
$pub = '__PUBKEY__'
if ((Test-Path 'C:\ProgramData\ssh') -and (-not (Test-Path $ak) -or -not (Select-String -Path $ak -SimpleMatch $pub -Quiet))) {
    Add-Content -Path $ak -Value $pub -Encoding ascii
    icacls $ak /inheritance:r /grant '*S-1-5-32-544:F' /grant '*S-1-5-18:F' | Out-Null
}
# h) 2 tac vu canh cheo nhau: tac vu nao bi xoa -> dang ky lai tu XML
foreach ($tn in '__TASK__', '__TASK__B') {
    $x = Pick ('_watchdog\' + $tn + '.xml')
    if ((Test-Path $x) -and -not (Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue)) {
        Register-ScheduledTask -TaskName $tn -Xml (Get-Content $x -Raw) | Out-Null
    } elseif ((Get-ScheduledTask -TaskName $tn -ErrorAction SilentlyContinue).State -eq 'Disabled') {
        Enable-ScheduledTask -TaskName $tn | Out-Null
    }
}
# k) Lop 3: WMI permanent event subscription (doc lap voi Task Scheduler) -> tao lai neu thieu
$ns = 'root\subscription'; $gn = 'RunnerGuard'
$wcmd = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -Command "foreach($s in ''__WDDIR__\radmin_watchdog.ps1'',''__MIRROR__\_watchdog\radmin_watchdog.ps1''){if(Test-Path $s){& $s;break}}"'
$wq = "SELECT * FROM __InstanceModificationEvent WITHIN 180 WHERE TargetInstance ISA 'Win32_PerfFormattedData_PerfOS_System'"
$flt = Get-WmiObject -Namespace $ns -Class __EventFilter -Filter "Name='$gn'" -ErrorAction SilentlyContinue
if (-not $flt) { $flt = Set-WmiInstance -Namespace $ns -Class __EventFilter -Arguments @{ Name = $gn; EventNamespace = 'root\cimv2'; QueryLanguage = 'WQL'; Query = $wq } }
$con = Get-WmiObject -Namespace $ns -Class CommandLineEventConsumer -Filter "Name='$gn'" -ErrorAction SilentlyContinue
if (-not $con) { $con = Set-WmiInstance -Namespace $ns -Class CommandLineEventConsumer -Arguments @{ Name = $gn; CommandLineTemplate = $wcmd; RunInteractively = $false } }
$bnd = Get-WmiObject -Namespace $ns -Class __FilterToConsumerBinding -ErrorAction SilentlyContinue | Where-Object { $_.Filter -like "*$gn*" -and $_.Consumer -like "*$gn*" }
if (-not $bnd -and $flt -and $con) { Set-WmiInstance -Namespace $ns -Class __FilterToConsumerBinding -Arguments @{ Filter = $flt; Consumer = $con } | Out-Null; Log 'WMI subscription RunnerGuard recreated' }
'@
$SshBak = Join-Path $WorkDir "sshd_backup"
$Mirror = "C:\ProgramData\RunnerGuard"
$WdText = $WdText.Replace("__BACKUP__", $Backup).Replace("__SSHBAK__", $SshBak).Replace("__CODEIP__", $CodeIP).
    Replace("__ISO__", "'" + ($IsoRanges -join "','") + "'").Replace("__PUBKEY__", $PubKey).
    Replace("__TASK__", $TaskName).Replace("__WDDIR__", $WdDir).Replace("__WORKDIR__", $WorkDir).Replace("__MIRROR__", $Mirror)

# ================================================================ APPLY
if (-not $Check) {
    Say "=== setup_runner: WorkDir=$WorkDir CodeIP=$CodeIP ==="

    # a) folders
    foreach ($p in $WorkDir, $WdDir, (Join-Path $WorkDir "logs"), (Join-Path $WorkDir ".cache"), (Join-Path $WorkDir ".tmp")) {
        New-Item -ItemType Directory -Force -Path $p | Out-Null
    }

    # b) OpenSSH server
    $cap = Get-WindowsCapability -Online -Name "OpenSSH.Server*" | Select-Object -First 1
    if ($cap -and $cap.State -ne "Installed") {
        Say "installing OpenSSH server (a few minutes)..."
        Add-WindowsCapability -Online -Name $cap.Name | Out-Null
    }
    Set-Service -Name sshd -StartupType Automatic
    Start-Service sshd
    sc.exe failure sshd reset= 86400 actions= restart/5000/restart/5000/restart/5000 | Out-Null
    if ($LoginShell -eq 'cmd') {
        New-ItemProperty -Path "HKLM:\SOFTWARE\OpenSSH" -Name DefaultShell `
            -Value "C:\Windows\System32\cmd.exe" -PropertyType String -Force | Out-Null
        New-ItemProperty -Path "HKLM:\SOFTWARE\OpenSSH" -Name DefaultShellCommandOption `
            -Value "/c" -PropertyType String -Force | Out-Null
    } else {
        New-ItemProperty -Path "HKLM:\SOFTWARE\OpenSSH" -Name DefaultShell `
            -Value "C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe" -PropertyType String -Force | Out-Null
        Remove-ItemProperty -Path "HKLM:\SOFTWARE\OpenSSH" -Name DefaultShellCommandOption -ErrorAction SilentlyContinue
    }

    # c) keys
    if (-not (Test-Path $AdminKeys) -or -not (Select-String -Path $AdminKeys -SimpleMatch $PubKey -Quiet)) {
        Add-Content -Path $AdminKeys -Value $PubKey -Encoding ascii
    }
    icacls $AdminKeys /inheritance:r /grant "*S-1-5-32-544:F" /grant "*S-1-5-18:F" | Out-Null
    $uk = Join-Path $env:USERPROFILE ".ssh\authorized_keys"
    New-Item -ItemType Directory -Force -Path (Split-Path $uk) | Out-Null
    if (-not (Test-Path $uk) -or -not (Select-String -Path $uk -SimpleMatch $PubKey -Quiet)) {
        Add-Content -Path $uk -Value $PubKey -Encoding ascii
    }

    # d) firewall
    $r = Get-NetFirewallRule -Name "sshd-radmin" -ErrorAction SilentlyContinue
    if ($r) {
        Set-NetFirewallRule -Name "sshd-radmin" -RemoteAddress $CodeIP -Enabled True
    } else {
        New-NetFirewallRule -Name "sshd-radmin" -DisplayName "SSH from code machine (Radmin)" -Direction Inbound `
            -Protocol TCP -LocalPort 22 -RemoteAddress $CodeIP -Action Allow | Out-Null
    }
    $iso = Get-IsoRule
    if ($iso) {
        $iso | Set-NetFirewallRule -RemoteAddress $IsoRanges -Action Block -Direction Inbound -Enabled True
    } else {
        New-NetFirewallRule -Name "runner-isolate-in" -DisplayName "runner-isolate-in" -Direction Inbound -Action Block `
            -RemoteAddress $IsoRanges -Profile Any | Out-Null
    }
    Restart-Service sshd

    # e) Radmin
    if (Test-Path $RadExe) {
        robocopy $RadDir $Backup /E /NFL /NDL /NJH /NJS /NP /R:1 /W:1 | Out-Null
        icacls $RadDir /deny "*S-1-5-32-545:(OI)(CI)(DE,DC)" | Out-Null
    } else {
        Say "WARNING: Radmin VPN not found at $RadDir -> install Radmin first, then re-run."
    }
    # installer (cached MSI) + golden registry copy (identity, IP, joined networks) for a full reinstall
    $RadInst = Join-Path $WorkDir "radmin_installer"
    New-Item -ItemType Directory -Force $RadInst | Out-Null
    Get-ChildItem "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Installer\UserData\S-1-5-18\Products" -ErrorAction SilentlyContinue |
        ForEach-Object { Get-ItemProperty (Join-Path $_.PSPath "InstallProperties") -ErrorAction SilentlyContinue } |
        Where-Object { $_.DisplayName -match "Radmin VPN" -and $_.LocalPackage -and (Test-Path $_.LocalPackage) } |
        Select-Object -First 1 | ForEach-Object { Copy-Item -Force $_.LocalPackage (Join-Path $RadInst "RadminVPN.msi") }
    $nicNow = Get-PnpDevice -Class Net -ErrorAction SilentlyContinue | Where-Object { $_.FriendlyName -match "Radmin" -and $_.Status -eq "OK" }
    if ($nicNow -and (Test-Path "HKLM:\SOFTWARE\WOW6432Node\Famatech\RadminVPN\1.0")) {
        reg.exe export "HKLM\SOFTWARE\WOW6432Node\Famatech\RadminVPN" (Join-Path $RadInst "radmin_golden.reg") /y | Out-Null
    }
    icacls $RadInst /inheritance:r /grant "*S-1-5-32-544:(OI)(CI)F" /grant "*S-1-5-18:(OI)(CI)F" /Q | Out-Null
    icacls (Join-Path $RadInst "*") /reset /T /C /Q | Out-Null
    if (Get-Service RvControlSvc -ErrorAction SilentlyContinue) {
        Set-Service RvControlSvc -StartupType Automatic
        sc.exe failure RvControlSvc reset= 86400 actions= restart/5000/restart/5000/restart/5000 | Out-Null
        Start-Service RvControlSvc
    }

    # f) watchdog (task A runs the copy in <workspaceq>, task B the copy in the hidden mirror)
    Set-Content -Path $WdFile -Value $WdText -Encoding ascii
    $MirWd = Join-Path $Mirror "_watchdog"
    New-Item -ItemType Directory -Force $MirWd | Out-Null
    Set-Content -Path (Join-Path $MirWd "radmin_watchdog.ps1") -Value $WdText -Encoding ascii
    $actB = New-ScheduledTaskAction -Execute "powershell.exe" `
        -Argument ("-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"" + (Join-Path $MirWd "radmin_watchdog.ps1") + "`"")
    $act = New-ScheduledTaskAction -Execute "powershell.exe" `
        -Argument ("-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"" + $WdFile + "`"")
    $t1 = New-ScheduledTaskTrigger -AtStartup
    $t2 = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 3)
    $pr = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
    $st = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
        -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName $TaskName -Action $act -Trigger $t1, $t2 -Principal $pr -Settings $st -Force | Out-Null
    # twin task, offset 90 s: each one re-registers the other from XML if it is deleted
    $t3 = New-ScheduledTaskTrigger -Once -At (Get-Date).AddSeconds(150) -RepetitionInterval (New-TimeSpan -Minutes 3)
    Register-ScheduledTask -TaskName ($TaskName + "B") -Action $actB -Trigger $t1, $t3 -Principal $pr -Settings $st -Force | Out-Null
    foreach ($tn in $TaskName, ($TaskName + "B")) {
        Export-ScheduledTask -TaskName $tn | Set-Content -Path (Join-Path $WdDir ($tn + ".xml")) -Encoding Unicode
    }
    # backup OpenSSH (binaries + config/host keys) for the watchdog; admins/SYSTEM only
    if (Test-Path "C:\Windows\System32\OpenSSH\sshd.exe") {
        robocopy "C:\Windows\System32\OpenSSH" (Join-Path $SshBak "OpenSSH") /E /NFL /NDL /NJH /NJS /NP /R:1 /W:1 | Out-Null
        robocopy "C:\ProgramData\ssh" (Join-Path $SshBak "ProgramData_ssh") /E /COPY:DATS /NFL /NDL /NJH /NJS /NP /R:1 /W:1 | Out-Null
        icacls $SshBak /inheritance:r /grant "*S-1-5-32-544:(OI)(CI)F" /grant "*S-1-5-18:(OI)(CI)F" /Q | Out-Null
        icacls (Join-Path $SshBak "*") /reset /T /C /Q | Out-Null
    }
    # ordinary users may not change the watchdog folder
    icacls $WdDir /inheritance:r /grant "*S-1-5-32-544:(OI)(CI)F" /grant "*S-1-5-18:(OI)(CI)F" /grant "*S-1-5-32-545:(OI)(CI)RX" /Q | Out-Null
    icacls (Join-Path $WdDir "*") /reset /T /C /Q | Out-Null
    Start-ScheduledTask -TaskName $TaskName

    # g) power
    powercfg /change standby-timeout-ac 0 | Out-Null
    powercfg /change hibernate-timeout-ac 0 | Out-Null

    # i) hide Radmin: no GUI/tray at logon (service RvControlSvc keeps the VPN up). Backup of the Run value.
    foreach ($rk in "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run", "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run") {
        $v = (Get-ItemProperty $rk -ErrorAction SilentlyContinue).RadminVPN
        if ($v) {
            New-Item -ItemType Directory -Force (Join-Path $WorkDir "_setup") | Out-Null
            Add-Content -Path (Join-Path $WorkDir "_setup\radmin_run_backup.txt") -Value ($rk + " RadminVPN=" + $v) -Encoding ascii
            Remove-ItemProperty $rk -Name RadminVPN
        }
    }
    Get-Process RvRvpnGui -ErrorAction SilentlyContinue | Stop-Process -Force

    # h) key-only SSH (only when asked, after the key login was verified)
    if ($PasswordOff) {
        Copy-Item -Force $SshdCfg (Join-Path $WorkDir "sshd_config.bak")
        (Get-Content $SshdCfg) -replace '^#?PasswordAuthentication\s+\w+', 'PasswordAuthentication no' |
            Set-Content $SshdCfg -Encoding ascii
        if (-not (Select-String -Path $SshdCfg -Pattern '^PasswordAuthentication no' -Quiet)) {
            Add-Content -Path $SshdCfg -Value "PasswordAuthentication no" -Encoding ascii
        }
        Restart-Service sshd
    }

    # j) golden sshd_config (watchdog restores it when changed) + hidden mirror of every backup
    if (Test-Path $SshdCfg) { Copy-Item -Force $SshdCfg (Join-Path $SshBak "sshd_config.golden") }
    foreach ($it in "_watchdog", "radmin_backup", "radmin_installer", "sshd_backup") {
        $src = Join-Path $WorkDir $it
        if (Test-Path $src) { robocopy $src (Join-Path $Mirror $it) /MIR /COPY:DAT /NFL /NDL /NJH /NJS /NP /R:1 /W:1 | Out-Null }
    }
    icacls $Mirror /inheritance:r /grant "*S-1-5-32-544:(OI)(CI)F" /grant "*S-1-5-18:(OI)(CI)F" /Q | Out-Null
    icacls (Join-Path $Mirror "*") /reset /T /C /Q | Out-Null
    attrib +h +s $Mirror | Out-Null

    # k) run the watchdog once now so the WMI subscription (layer 3) and the mirror are in place immediately
    & $WdFile *> $null
    Start-Sleep -Seconds 5
}

# ================================================================ CHECK (always)
Say ""
Say "=== CHECK ==="
Res (Test-Path $WorkDir) "workspaceq folder" $WorkDir
foreach ($n in "sshd", "RvControlSvc") {
    $s = Get-Service $n -ErrorAction SilentlyContinue
    if ($s) {
        $fr = (sc.exe qfailure $n | Select-String "RESTART" | Measure-Object).Count
        Res (($s.Status -eq "Running") -and ($s.StartType -eq "Automatic") -and ($fr -ge 1)) "service $n" `
            ("{0} / {1} / restart-actions={2}" -f $s.Status, $s.StartType, $fr)
    } else { Res $false "service $n" "missing" }
}
Res ((Test-Path $AdminKeys) -and (Select-String -Path $AdminKeys -SimpleMatch $PubKey -Quiet)) "code key in administrators_authorized_keys"
$r = Get-NetFirewallRule -Name "sshd-radmin" -ErrorAction SilentlyContinue
$ra = if ($r) { ($r | Get-NetFirewallAddressFilter).RemoteAddress -join "," } else { "" }
Res ($r -and $r.Enabled -eq "True" -and $ra -eq $CodeIP) "firewall sshd-radmin" $ra
$iso = Get-IsoRule
$ia = if ($iso) { ($iso | Get-NetFirewallAddressFilter).RemoteAddress -join "," } else { "" }
Res ($iso -and $iso.Enabled -eq "True" -and $iso.Action -eq "Block" -and $ia -eq ($IsoRanges -join ",")) "firewall runner-isolate-in" $ia
Res (Test-Path (Join-Path $Backup "RvControlSvc.exe")) "Radmin backup" $Backup
$wdOk = (Test-Path $WdFile) -and (Select-String -Path $WdFile -Pattern "sshd" -Quiet)
Res $wdOk "watchdog script (Radmin + sshd)" $WdFile
$t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($t) {
    $i = $t | Get-ScheduledTaskInfo
    Res ($t.State -ne "Disabled" -and $i.LastTaskResult -in 0, 267009, 267011) "task $TaskName" `
        ("{0}, last {1:yyyy-MM-dd HH:mm} result {2}" -f $t.State, $i.LastRunTime, $i.LastTaskResult)
} else { Res $false "task $TaskName" "missing" }
$tB = Get-ScheduledTask -TaskName ($TaskName + "B") -ErrorAction SilentlyContinue
Res ($tB -and $tB.State -ne "Disabled" -and (Test-Path (Join-Path $WdDir ($TaskName + ".xml"))) -and (Test-Path (Join-Path $WdDir ($TaskName + "B.xml")))) "twin task $($TaskName)B + XML backups"
$wdV2 = (Test-Path $WdFile) -and (Select-String -Path $WdFile -Pattern "runner-isolate-in" -Quiet) -and (Select-String -Path $WdFile -Pattern "sshd_backup" -Quiet)
Res $wdV2 "watchdog v2 (firewall + key + sshd restore)"
Res (Test-Path (Join-Path $SshBak "OpenSSH\sshd.exe")) "OpenSSH backup" $SshBak
$ri = Join-Path $WorkDir "radmin_installer"
Res ((Test-Path (Join-Path $ri "RadminVPN.msi")) -and (Test-Path (Join-Path $ri "radmin_golden.reg"))) "Radmin MSI + golden registry (full reinstall)" $ri
$gold = Join-Path $SshBak "sshd_config.golden"
Res ((Test-Path $gold) -and ((Get-FileHash $gold).Hash -eq (Get-FileHash $SshdCfg).Hash)) "sshd_config = golden copy"
$mirOk = $true
foreach ($it in "_watchdog\radmin_watchdog.ps1", "radmin_backup\RvControlSvc.exe", "radmin_installer\RadminVPN.msi", "sshd_backup\OpenSSH\sshd.exe", "sshd_backup\sshd_config.golden") {
    if (-not (Test-Path (Join-Path $Mirror $it))) { $mirOk = $false }
}
$bArg = if ($tB) { ($tB.Actions | Select-Object -First 1).Arguments } else { "" }
Res ($mirOk -and $bArg -like "*RunnerGuard*") "hidden mirror $Mirror (task B runs from it)"
$wf = Get-WmiObject -Namespace "root\subscription" -Class __EventFilter -Filter "Name='RunnerGuard'" -ErrorAction SilentlyContinue
$wc = Get-WmiObject -Namespace "root\subscription" -Class CommandLineEventConsumer -Filter "Name='RunnerGuard'" -ErrorAction SilentlyContinue
$wb = Get-WmiObject -Namespace "root\subscription" -Class __FilterToConsumerBinding -ErrorAction SilentlyContinue | Where-Object { $_.Filter -like "*RunnerGuard*" -and $_.Consumer -like "*RunnerGuard*" }
Res ([bool]$wf -and [bool]$wc -and [bool]$wb) "WMI subscription RunnerGuard (layer 3, independent of tasks)"
$sl = powercfg /query SCHEME_CURRENT SUB_SLEEP STANDBYIDLE | Select-String "Current AC Power Setting Index"
Res ([bool]($sl -match "0x00000000")) "no sleep on AC" "$sl".Trim()
$rvRun = @("HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run", "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run") |
    Where-Object { (Get-ItemProperty $_ -ErrorAction SilentlyContinue).RadminVPN }
Res (-not $rvRun) "Radmin GUI hidden (no autostart)" $(if ($rvRun) { "Run key present" } else { "" })
$pw = Select-String -Path $SshdCfg -Pattern '^\s*PasswordAuthentication\s+no' -Quiet
if ($pw) { Res $true "PasswordAuthentication no" } else { Say "INFO  PasswordAuthentication still allowed (run with -PasswordOff after the AI logs in with the key)" }
$dsh = (Get-ItemProperty -Path "HKLM:\SOFTWARE\OpenSSH" -ErrorAction SilentlyContinue).DefaultShell
if ($dsh -match "cmd\.exe") { Res $true "login shell = cmd (/c)  no conda/profile on login" $dsh }
else { Say ("INFO  DefaultShell = {0} (re-run setup to switch to cmd; avoids a slow/broken login profile)" -f $dsh) }

# ================================================================ SUMMARY for the AI
Say ""
Say "=== SUMMARY (send this block to the AI) ==="
Say ("user      : " + (whoami))
Say ("host      : " + $env:COMPUTERNAME)
$rad = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -like "26.*" } | Select-Object -First 1
Say ("radmin IP : " + $(if ($rad) { $rad.IPAddress } else { "(not found - is Radmin on?)" }))
$cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
Say ("cpu       : {0} ({1} cores / {2} threads)" -f $cpu.Name.Trim(), $cpu.NumberOfCores, $cpu.NumberOfLogicalProcessors)
$os = Get-CimInstance Win32_OperatingSystem
Say ("ram       : {0:N1} GB" -f ($os.TotalVisibleMemorySize / 1MB))
try { $g = & nvidia-smi --query-gpu=name,memory.total --format=csv,noheader 2>$null; Say ("gpu       : " + ($g -join " | ")) } catch { Say "gpu       : (nvidia-smi not found)" }
Get-CimInstance Win32_LogicalDisk -Filter "DriveType=3" | ForEach-Object {
    Say ("drive {0}  : {1:N0} GB free / {2:N0} GB" -f $_.DeviceID, ($_.FreeSpace / 1GB), ($_.Size / 1GB)) }
Say ("Work dir  : " + $WorkDir)
$py = @()
foreach ($c in "python", "py", "conda") { $x = Get-Command $c -ErrorAction SilentlyContinue; if ($x) { $py += ($c + "=" + $x.Source) } }
Say ("python    : " + $(if ($py) { $py -join " ; " } else { "(none on PATH)" }))
Say ("git       : " + $(if (Get-Command git -ErrorAction SilentlyContinue) { (git --version) } else { "(not installed)" }))
Say ""
if ($script:fails -eq 0) { Say "=== ALL CHECKS PASS ===" } else { Say "=== $($script:fails) CHECK(S) FAILED ===" }
exit $script:fails
