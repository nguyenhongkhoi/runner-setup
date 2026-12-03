# wheels_install.ps1 -- on the runner WITHOUT usable internet: install wheels copied by peer_xfer.py into a venv
# inside the work folder (offline, --no-index), then check imports + one CUDA matmul.
# Never touches the base Python (used only for -m venv when the venv does not exist yet).
#   powershell -NoProfile -ExecutionPolicy Bypass -File wheels_install.ps1 -BasePython "C:\Program Files\Python311\python.exe" `
#       -Work D:\workspaceq -Venv D:\workspaceq\venv_monet_cuda -Wheels D:\workspaceq\_setup\peer\wheels_in
# Log markers: INSTALL_OK / INSTALL_FAIL
param(
    [Parameter(Mandatory = $true)][string]$Work,
    [Parameter(Mandatory = $true)][string]$Venv,
    [Parameter(Mandatory = $true)][string]$Wheels,
    [string]$BasePython = "",
    [string]$Packages = "torch,numpy,scipy,pyyaml,matplotlib,tqdm,pytest",
    [string]$Log = ""
)
$ErrorActionPreference = "Continue"
if (-not $Log) { $Log = Join-Path $Work "logs\wheels_install.log" }
New-Item -ItemType Directory -Force -Path (Split-Path $Log) | Out-Null
function W([string]$m) { Add-Content -Path $Log -Value ((Get-Date -Format s) + " " + $m) -Encoding ascii }

$env:TEMP = Join-Path $Work ".tmp"; $env:TMP = $env:TEMP
$env:PIP_CACHE_DIR = Join-Path $Work ".cache\pip"
New-Item -ItemType Directory -Force -Path $env:TEMP, $env:PIP_CACHE_DIR | Out-Null

function Run-Exe([string]$exe, [string[]]$a, [string]$tag) {
    $o = Join-Path $env:TEMP ("wi_" + $tag + ".out"); $e = Join-Path $env:TEMP ("wi_" + $tag + ".err")
    W ($tag + ": " + $exe + " " + ($a -join " "))
    $p = Start-Process -FilePath $exe -ArgumentList $a -NoNewWindow -Wait -PassThru -RedirectStandardOutput $o -RedirectStandardError $e
    Get-Content $o, $e -ErrorAction SilentlyContinue | Add-Content -Path $Log -Encoding ascii
    Remove-Item $o, $e -ErrorAction SilentlyContinue
    W ($tag + " exit " + $p.ExitCode)
    return $p.ExitCode
}

$py = Join-Path $Venv "Scripts\python.exe"
if (-not (Test-Path $py)) {
    if (-not $BasePython -or -not (Test-Path $BasePython)) { W "INSTALL_FAIL no venv and no -BasePython"; exit 1 }
    if ((Run-Exe $BasePython @("-m", "venv", ('"' + $Venv + '"')) "venv") -ne 0) { W "INSTALL_FAIL venv"; exit 1 }
}
$rc = Run-Exe $py (@("-m", "pip", "install", "--no-index", "--find-links", ('"' + $Wheels + '"'), "--disable-pip-version-check",
        "--progress-bar", "off") + $Packages.Split(",")) "pip"
if ($rc -ne 0) { W "INSTALL_FAIL pip"; exit 1 }

$chk = Join-Path $env:TEMP "wheels_check.py"
@'
import importlib, sys
mods = ["torch", "numpy", "scipy", "yaml", "matplotlib", "tqdm", "pytest"]
bad = []
for m in mods:
    try:
        v = getattr(importlib.import_module(m), "__version__", "?")
        print("import", m, v)
    except Exception as e:
        bad.append(m); print("IMPORT_ERROR", m, repr(e))
import torch
print("torch", torch.__version__, "cuda build", torch.version.cuda, "available", torch.cuda.is_available())
ok = not bad and torch.cuda.is_available()
if torch.cuda.is_available():
    d = torch.device("cuda:0")
    a = torch.randn(1024, 1024, device=d); b = a @ a.T
    torch.cuda.synchronize()
    print("gpu", torch.cuda.get_device_name(0), "matmul ok", float(b.trace()) > 0)
print("CHECK_OK" if ok else "CHECK_BAD")
sys.exit(0 if ok else 3)
'@ | Set-Content -Path $chk -Encoding ascii
$rc = Run-Exe $py @("-I", ('"' + $chk + '"')) "check"
Remove-Item $chk -ErrorAction SilentlyContinue
if ($rc -eq 0) { W "INSTALL_OK" } else { W "INSTALL_FAIL check" }
