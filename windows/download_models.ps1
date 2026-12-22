param(
    [Parameter(Mandatory = $false)]
    [string]$TargetDir = $PSScriptRoot,
    [switch]$Force
)

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

New-Item -ItemType Directory -Force -Path $TargetDir | Out-Null

$speechUrl = "https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models/en-ru-uk.tzf.gz"
$vadUrl    = "https://github.com/snakers4/silero-vad/raw/master/src/silero_vad/data/silero_vad.onnx"

$speechDest = Join-Path $TargetDir "speech.model"
$speechGz   = Join-Path $TargetDir "speech.model.gz"
$vadDest    = Join-Path $TargetDir "vad.model"

function Download-FileWithProgress {
    param([string]$Url, [string]$OutFile, [string]$Label)
    Write-Host "Downloading $Label..." -ForegroundColor Cyan
    $ProgressPreference = 'SilentlyContinue'
    Invoke-WebRequest -Uri $Url -OutFile $OutFile -UseBasicParsing
    $ProgressPreference = 'Continue'
    if (-not (Test-Path $OutFile) -or (Get-Item $OutFile).Length -lt 100000) {
        throw "Downloaded file '$OutFile' looks invalid or incomplete."
    }
}

function Expand-GZipFile {
    param([string]$InFile, [string]$OutFile)
    Write-Host "Decompressing speech.model..." -ForegroundColor Cyan
    $inStream  = [System.IO.File]::OpenRead($InFile)
    $gzStream  = New-Object System.IO.Compression.GZipStream($inStream, [System.IO.Compression.CompressionMode]::Decompress)
    $outStream = [System.IO.File]::Create($OutFile)
    try {
        $gzStream.CopyTo($outStream)
    } finally {
        $outStream.Close()
        $gzStream.Close()
        $inStream.Close()
    }
}

if ($Force -or -not (Test-Path $speechDest)) {
    Download-FileWithProgress -Url $speechUrl -OutFile $speechGz -Label "TinyASR en-ru-uk (~32 MB)"
    Expand-GZipFile -InFile $speechGz -OutFile $speechDest
    Remove-Item -Force $speechGz
    Write-Host "Saved: $speechDest" -ForegroundColor Green
} else {
    Write-Host "Already exists: $speechDest" -ForegroundColor DarkGray
}

if ($Force -or -not (Test-Path $vadDest)) {
    Download-FileWithProgress -Url $vadUrl -OutFile $vadDest -Label "Silero VAD (~2 MB)"
    Write-Host "Saved: $vadDest" -ForegroundColor Green
} else {
    Write-Host "Already exists: $vadDest" -ForegroundColor DarkGray
}
