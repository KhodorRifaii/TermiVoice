# TermiVoice Windows setup (Groq whisper-large-v3 — zero local whisper.cpp build needed)
# Usage:
#   powershell -ExecutionPolicy Bypass -File setup.ps1 [-Check]
param(
    [switch]$Check
)

$ErrorActionPreference = "Stop"
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$ConfigDir = Join-Path $env:USERPROFILE ".config\termivoice"
$KeyFile   = Join-Path $ConfigDir "groq_key"

Write-Host "🎙  TermiVoice Windows Setup (Groq whisper-large-v3)" -ForegroundColor Cyan
Write-Host "────────────────────────────────────────────────────"

$Missing = 0

$py = Get-Command python -ErrorAction SilentlyContinue
if (-not $py) { $py = Get-Command python3 -ErrorAction SilentlyContinue }
if ($py) {
    Write-Host "✓ python:      $($py.Source)" -ForegroundColor Green
} else {
    Write-Host "✗ python:      missing (install Python 3.8+ from python.org or winget install Python.Python.3.12)" -ForegroundColor Red
    $Missing = 1
}

$ff = Get-Command ffmpeg -ErrorAction SilentlyContinue
if ($ff) {
    Write-Host "✓ ffmpeg:      $($ff.Source)" -ForegroundColor Green
} else {
    Write-Host "✗ ffmpeg:      missing" -ForegroundColor Yellow
    if (-not $Check -and (Get-Command winget -ErrorAction SilentlyContinue)) {
        Write-Host "  → Installing ffmpeg via winget..."
        winget install --id Gyan.FFmpeg -e --accept-source-agreements --accept-package-agreements
    } else {
        Write-Host "  → Install with: winget install Gyan.FFmpeg"
        $Missing = 1
    }
}

$hasKey = ($env:GROQ_API_KEY -and $env:GROQ_API_KEY.Trim().Length -gt 0) -or (Test-Path $KeyFile)
if ($hasKey) {
    Write-Host "✓ Groq key:    configured" -ForegroundColor Green
} else {
    Write-Host "✗ Groq key:    missing" -ForegroundColor Yellow
    if (-not $Check) {
        Write-Host "  Get a free API key at: https://console.groq.com/keys" -ForegroundColor Cyan
        $secKey = Read-Host "  Paste your GROQ_API_KEY (masked, or press Enter to skip)" -AsSecureString
        $key = [System.Net.NetworkCredential]::new("", $secKey).Password.Trim()
        if ($key.Length -gt 0) {
            New-Item -ItemType Directory -Force -Path $ConfigDir | Out-Null
            Set-Content -Path $KeyFile -Value $key -NoNewline
            $key = $null
            icacls "$KeyFile" /inheritance:r /grant:r "$($env:USERNAME):(R,W)" | Out-Null
            Write-Host "✓ Groq key:    saved to $KeyFile (restricted to current user)" -ForegroundColor Green
        } else {
            Write-Host "  → Set `$env:GROQ_API_KEY later or re-run setup.ps1."
            $Missing = 1
        }
    } else {
        $Missing = 1
    }
}

if ($Check -and $Missing -ne 0) {
    exit 1
}

Write-Host "────────────────────────────────────────────────────"
Write-Host "Ready! Run: python `"$ScriptDir\listen.py`"" -ForegroundColor Green
