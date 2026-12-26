# Installs the DiscoFetch stem engine into its own Python environment.
#   powershell -ExecutionPolicy Bypass -File engine\setup.ps1          NVIDIA GPU
#   powershell -ExecutionPolicy Bypass -File engine\setup.ps1 -Cpu     no NVIDIA GPU (much slower)
# To uninstall, delete the folder it was installed to (default: %USERPROFILE%\.discofetch).
param(
    [string]$EngineDir = (Join-Path $env:USERPROFILE '.discofetch'),
    [switch]$Cpu,
    [switch]$Dev,
    [switch]$SkipModels
)
$ErrorActionPreference = 'Stop'

function Find-Uv {
    $cmd = Get-Command uv -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $pkgs = Join-Path $env:LOCALAPPDATA 'Microsoft\WinGet\Packages'
    if (Test-Path $pkgs) {
        $hit = Get-ChildItem $pkgs -Filter 'astral-sh.uv*' -Directory |
            ForEach-Object { Get-ChildItem $_.FullName -Filter uv.exe -Recurse } | Select-Object -First 1
        if ($hit) { return $hit.FullName }
    }
    return $null
}

# Native commands do not throw on failure in Windows PowerShell, so check every exit code.
function Invoke-Checked([string]$Exe, [string[]]$Arguments) {
    & $Exe @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Exe failed with exit code $LASTEXITCODE" }
}

$uv = Find-Uv
if (-not $uv) { throw 'uv was not found. Install it with: winget install astral-sh.uv   then run this script again.' }

$envDir = Join-Path $EngineDir 'env'
$python = Join-Path $envDir 'Scripts\python.exe'
New-Item -ItemType Directory -Force -Path $EngineDir | Out-Null
if (-not (Test-Path $python)) { Invoke-Checked $uv @('venv', '--python', '3.12', $envDir) }

$backend = if ($Cpu) { 'cpu' } else { 'cu130' }
Write-Host "Installing PyTorch ($backend) and the stem engine. This is a large download."
# torchaudio 2.11 is the last release with Windows builds, so torch is pinned to match it.
Invoke-Checked $uv @('pip', 'install', '--python', $python, '--torch-backend', $backend, 'torch==2.11.0', 'torchaudio==2.11.0')
$pkg = if ($Dev) { "$PSScriptRoot[dev]" } else { $PSScriptRoot }
$install = @('pip', 'install', '--python', $python, '--torch-backend', $backend)
if ($Dev) { $install += '-e' }
Invoke-Checked $uv ($install + @($pkg))

if (-not $SkipModels) {
    Invoke-Checked $python @('-m', 'discostems.cli', 'setup', '--engine-dir', $EngineDir)
}
Write-Host "Done. Engine folder: $EngineDir"
