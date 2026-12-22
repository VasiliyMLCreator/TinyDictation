param(
    [switch]$SkipModels
)

$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot

cargo build --release

$outDir = Join-Path $PSScriptRoot "dist"
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
Copy-Item -Force (Join-Path $PSScriptRoot "target\release\TinyDictation.exe") (Join-Path $outDir "TinyDictation.exe")

if (-not $SkipModels) {
    & (Join-Path $PSScriptRoot "download_models.ps1") -TargetDir $outDir
}

Write-Host "Ready: $outDir\TinyDictation.exe" -ForegroundColor Green
