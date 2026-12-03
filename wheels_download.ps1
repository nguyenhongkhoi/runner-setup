# wheels_download.ps1 -- on a runner WITH good internet: download torch (CUDA build) + extra packages as wheels
# for ANOTHER runner (other Python version), to copy there with peer_xfer.py and install offline.
# Only downloads (pip download): installs nothing. Cache / temp stay inside -Work.
#   powershell -NoProfile -ExecutionPolicy Bypass -File wheels_download.ps1 -Python D:\workspaceq\venv\Scripts\python.exe `
#       -Work D:\workspaceq -Out D:\workspaceq\_setup\peer\wheels -PyVer 3.11 -Torch 2.8.0 -Cuda cu128
# Log markers: DL_DONE / DL_FAIL
param(
    [Parameter(Mandatory = $true)][string]$Python,
    [Parameter(Mandatory = $true)][string]$Work,
    [Parameter(Mandatory = $true)][string]$Out,
    [string]$PyVer = "3.11",
    [string]$Torch = "2.8.0",
    [string]$Cuda = "cu128",
    [string]$Extra = "numpy,scipy,pyyaml,matplotlib,tqdm,pytest",
    [string]$Log = ""
)
$ErrorActionPreference = "Continue"
if (-not $Log) { $Log = Join-Path $Work "logs\wheels_download.log" }
New-Item -ItemType Directory -Force -Path (Split-Path $Log), $Out | Out-Null
function W([string]$m) { Add-Content -Path $Log -Value ((Get-Date -Format s) + " " + $m) -Encoding ascii }

$env:TEMP = Join-Path $Work ".tmp"; $env:TMP = $env:TEMP
$env:PIP_CACHE_DIR = Join-Path $Work ".cache\pip"
New-Item -ItemType Directory -Force -Path $env:TEMP, $env:PIP_CACHE_DIR | Out-Null

$plat = @("--python-version", $PyVer, "--platform", "win_amd64", "--only-binary=:all:", "--timeout", "60", "--retries", "10",
    "--disable-pip-version-check", "--progress-bar", "off", "-d", $Out)

function Run-Pip([string[]]$a, [string]$tag) {
    $o = Join-Path $env:TEMP ("pip_" + $tag + ".out"); $e = Join-Path $env:TEMP ("pip_" + $tag + ".err")
    W ("pip " + ($a -join " "))
    $p = Start-Process -FilePath $Python -ArgumentList (@("-m", "pip") + $a) -NoNewWindow -Wait -PassThru `
        -RedirectStandardOutput $o -RedirectStandardError $e
    Get-Content $o, $e -ErrorAction SilentlyContinue | Add-Content -Path $Log -Encoding ascii
    Remove-Item $o, $e -ErrorAction SilentlyContinue
    W ("pip exit " + $p.ExitCode + " (" + $tag + ")")
    return $p.ExitCode
}

W ("=== start python=" + $Python + " target py" + $PyVer + " torch " + $Torch + "+" + $Cuda)
$rc1 = Run-Pip (@("download", ("torch==" + $Torch + "+" + $Cuda), "--index-url", ("https://download.pytorch.org/whl/" + $Cuda),
        "--extra-index-url", "https://pypi.org/simple") + $plat) "torch"
$rc2 = Run-Pip (@("download") + $Extra.Split(",") + @("--index-url", "https://pypi.org/simple") + $plat) "extra"

$files = Get-ChildItem $Out -File
$mb = [math]::Round((($files | Measure-Object Length -Sum).Sum) / 1MB, 1)
$files | ForEach-Object { W ("  " + $_.Name + "  " + [math]::Round($_.Length / 1MB, 1) + " MB") }
if ($rc1 -eq 0 -and $rc2 -eq 0) { W ("DL_DONE files=" + $files.Count + " MB=" + $mb) } else { W ("DL_FAIL torch=" + $rc1 + " extra=" + $rc2) }
