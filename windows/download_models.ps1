param(
    [Parameter(Mandatory = $false)]
    [string]$TargetDir = $PSScriptRoot,
    [switch]$Force,
    [switch]$SkipCleaner
)

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

New-Item -ItemType Directory -Force -Path $TargetDir | Out-Null

$speechUrl  = "https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models/en-ru-uk.tzf.gz"
$vadUrl     = "https://github.com/snakers4/silero-vad/raw/master/src/silero_vad/data/silero_vad.onnx"

$cleanerBaseUrl = "https://huggingface.co/Vasiliy585/tinydictation-cleaner-mdeberta-v3/resolve/main"
$cleanerOnnxUrl = "$cleanerBaseUrl/cleaner_fp16.onnx"
$cleanerTokUrl  = "$cleanerBaseUrl/tokenizer.json"
$cleanerCfgUrl  = "$cleanerBaseUrl/cleaner_config.json"

$speechDest  = Join-Path $TargetDir "speech.model"
$speechGz    = Join-Path $TargetDir "speech.model.gz"
$vadDest     = Join-Path $TargetDir "vad.model"
$cleanerOnnx = Join-Path $TargetDir "cleaner_fp16.onnx"
$cleanerTok  = Join-Path $TargetDir "tokenizer.json"
$cleanerCfg  = Join-Path $TargetDir "cleaner_config.json"

function Download-FileWithProgress {
    param([string]$Url, [string]$OutFile, [string]$Label, [int]$MinBytes = 100)
    Write-Host "Downloading $Label..." -ForegroundColor Cyan
    $ProgressPreference = 'SilentlyContinue'
    Invoke-WebRequest -Uri $Url -OutFile $OutFile -UseBasicParsing
    $ProgressPreference = 'Continue'
    if (-not (Test-Path $OutFile) -or (Get-Item $OutFile).Length -lt $MinBytes) {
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
    Download-FileWithProgress -Url $speechUrl -OutFile $speechGz -Label "TinyASR en-ru-uk (~32 MB)" -MinBytes 1000000
    Expand-GZipFile -InFile $speechGz -OutFile $speechDest
    Remove-Item -Force $speechGz
    Write-Host "Saved: $speechDest" -ForegroundColor Green
} else {
    Write-Host "Already exists: $speechDest" -ForegroundColor DarkGray
}

if ($Force -or -not (Test-Path $vadDest)) {
    Download-FileWithProgress -Url $vadUrl -OutFile $vadDest -Label "Silero VAD (~2 MB)" -MinBytes 100000
    Write-Host "Saved: $vadDest" -ForegroundColor Green
} else {
    Write-Host "Already exists: $vadDest" -ForegroundColor DarkGray
}

if (-not $SkipCleaner) {
    if ($Force -or -not (Test-Path $cleanerOnnx)) {
        Download-FileWithProgress -Url $cleanerOnnxUrl -OutFile $cleanerOnnx -Label "mDeBERTa cleaner FP16 ONNX (~531 MB)" -MinBytes 10000000
        Write-Host "Saved: $cleanerOnnx" -ForegroundColor Green
    } else {
        Write-Host "Already exists: $cleanerOnnx" -ForegroundColor DarkGray
    }

    if ($Force -or -not (Test-Path $cleanerTok)) {
        Download-FileWithProgress -Url $cleanerTokUrl -OutFile $cleanerTok -Label "mDeBERTa tokenizer.json (~16 MB)" -MinBytes 100000
        Write-Host "Saved: $cleanerTok" -ForegroundColor Green
    } else {
        Write-Host "Already exists: $cleanerTok" -ForegroundColor DarkGray
    }

    if ($Force -or -not (Test-Path $cleanerCfg)) {
        Download-FileWithProgress -Url $cleanerCfgUrl -OutFile $cleanerCfg -Label "mDeBERTa cleaner_config.json" -MinBytes 10
        Write-Host "Saved: $cleanerCfg" -ForegroundColor Green
    } else {
        Write-Host "Already exists: $cleanerCfg" -ForegroundColor DarkGray
    }
}
