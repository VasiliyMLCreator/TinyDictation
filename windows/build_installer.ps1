$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot

Write-Host "=== Building TinyDictation-Setup.exe (Windows 10/11 Installer) ===" -ForegroundColor Magenta

if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) {
    throw "Rust (cargo) не найден. Установите: winget install Rustlang.Rustup"
}

Write-Host "[1/2] Compiling TinyDictation.exe (release)..." -ForegroundColor Cyan
cargo build --release

$isccCandidates = @(
    "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe",
    "${env:ProgramFiles}\Inno Setup 6\ISCC.exe",
    "$env:LOCALAPPDATA\Programs\Inno Setup 6\ISCC.exe"
)
$iscc = $isccCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1

if (-not $iscc) {
    Write-Host "Inno Setup 6 не найден. Устанавливаю через winget..." -ForegroundColor Yellow
    winget install --id JRSoftware.InnoSetup --silent --accept-package-agreements --accept-source-agreements
    $iscc = $isccCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
}

if (-not $iscc) {
    throw "Не удалось найти ISCC.exe (Inno Setup 6). Установите Inno Setup 6 с https://jrsoftware.org/isinfo.php и повторите."
}

Write-Host "[2/2] Packaging single-file installer with Inno Setup..." -ForegroundColor Cyan
$issPath = Join-Path $PSScriptRoot "installer\TinyDictation.iss"
& $iscc $issPath

$setupExe = Join-Path $PSScriptRoot "dist\TinyDictation-Setup.exe"
Write-Host ""
Write-Host "Готово! Установочный файл создан: $setupExe" -ForegroundColor Green
