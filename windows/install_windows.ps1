param(
    [Parameter(Mandatory = $false)]
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA "TinyDictation"),
    [switch]$SkipShortcuts,
    [switch]$Launch
)

$ErrorActionPreference = "Stop"
Set-Location $PSScriptRoot

Write-Host "=== TinyDictation Windows Installer ===" -ForegroundColor Magenta

if (-not (Get-Command cargo -ErrorAction SilentlyContinue)) {
    throw "Rust (cargo) не найден. Установите Rust: winget install Rustlang.Rustup (и C++ Build Tools), затем перезапустите PowerShell."
}

Write-Host "[1/4] Compiling TinyDictation.exe (release)..." -ForegroundColor Cyan
cargo build --release

$builtExe = Join-Path $PSScriptRoot "target\release\TinyDictation.exe"
if (-not (Test-Path $builtExe)) {
    throw "Сборка завершилась, но файл $builtExe не найден."
}

Write-Host "[2/4] Installing to $InstallDir..." -ForegroundColor Cyan
New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null

# Stop existing TinyDictation process if running
Get-Process -Name "TinyDictation" -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
Start-Sleep -Milliseconds 300

$destExe = Join-Path $InstallDir "TinyDictation.exe"
Copy-Item -Force $builtExe $destExe

Write-Host "[3/4] Downloading speech.model & vad.model next to TinyDictation.exe..." -ForegroundColor Cyan
& (Join-Path $PSScriptRoot "download_models.ps1") -TargetDir $InstallDir

if (-not $SkipShortcuts) {
    Write-Host "[4/4] Creating Desktop and Start Menu shortcuts..." -ForegroundColor Cyan
    $wsh = New-Object -ComObject WScript.Shell

    $desktopLnk = Join-Path ([Environment]::GetFolderPath("Desktop")) "TinyDictation.lnk"
    $sc1 = $wsh.CreateShortcut($desktopLnk)
    $sc1.TargetPath = $destExe
    $sc1.WorkingDirectory = $InstallDir
    $sc1.IconLocation = "$destExe,0"
    $sc1.Description = "TinyDictation — Local Liquid Glass Voice Dictation"
    $sc1.Save()

    $startMenuDir = Join-Path $env:APPDATA "Microsoft\Windows\Start Menu\Programs"
    $startMenuLnk = Join-Path $startMenuDir "TinyDictation.lnk"
    $sc2 = $wsh.CreateShortcut($startMenuLnk)
    $sc2.TargetPath = $destExe
    $sc2.WorkingDirectory = $InstallDir
    $sc2.IconLocation = "$destExe,0"
    $sc2.Description = "TinyDictation — Local Liquid Glass Voice Dictation"
    $sc2.Save()
}

Write-Host ""
Write-Host "Installation complete!" -ForegroundColor Green
Write-Host "Executable: $destExe"
Write-Host "Models:     $InstallDir\speech.model, $InstallDir\vad.model"
Write-Host "Controls:   F8 = start/stop dictation, Enter = insert text."

if ($Launch) {
    Start-Process -FilePath $destExe -WorkingDirectory $InstallDir
}
