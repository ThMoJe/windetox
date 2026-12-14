<#
<title>WinDetox - One-Line PowerShell Launcher (get.ps1)</title><pre>
WinDetox - Auditable Bootstrap Launcher
Repository : https://github.com/ThMoJe/windetox

How to run (in PowerShell 7 or Windows PowerShell - NOT Command Prompt / cmd.exe):
  Right-click the Windows Start button -> click "Terminal (Admin)" or "PowerShell",
  paste either command below, and press Enter:

  Launch   : irm "https://windetox.thmoje.com" | iex
  Fallback : irm "https://github.com/ThMoJe/windetox/releases/latest/download/get.ps1" | iex

What this launcher does:
  1. Downloads windetox.ps1 and SHA256SUMS.txt from the latest verified GitHub Release.
  2. Verifies the SHA-256 checksum of windetox.ps1 before executing a single line.
  3. Stages windetox.ps1 in %LOCALAPPDATA%\WinDetox\ and launches it.
#>
& {
    $ErrorActionPreference = "Stop"
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    $baseUrl    = "https://github.com/ThMoJe/windetox/releases/latest/download"
    $installDir = if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA "WinDetox" } else { Join-Path $env:TEMP "WinDetox" }
    New-Item -ItemType Directory -Path $installDir -Force | Out-Null

    $targetPath = Join-Path $installDir "windetox.ps1"
    $tempPath   = Join-Path $installDir ("windetox_download_" + [guid]::NewGuid().ToString("N") + ".tmp")

    Write-Host "WinDetox: Downloading latest verified release from GitHub..." -ForegroundColor Cyan
    $headers = @{
        "Cache-Control" = "no-cache"
        "Pragma"        = "no-cache"
        "User-Agent"    = "WinDetox-Launcher"
    }
    $oldProgress = $ProgressPreference
    try {
        $ProgressPreference = "SilentlyContinue"
        $maxAttempts = 2
        $sumsText = $null
        for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
            $cb = [DateTime]::UtcNow.Ticks
            try {
                $sumsText = Invoke-RestMethod -Uri "$baseUrl/SHA256SUMS.txt?cb=$cb" -Headers $headers -TimeoutSec 30 -UseBasicParsing
                Invoke-WebRequest -Uri "$baseUrl/windetox.ps1?cb=$cb" -Headers $headers -TimeoutSec 30 -OutFile $tempPath -UseBasicParsing
                break
            } catch {
                if ($attempt -ge $maxAttempts) { throw }
                Write-Host "WinDetox: Transient download error ($($_.Exception.Message)). Retrying in 2 seconds..." -ForegroundColor Yellow
                Start-Sleep -Seconds 2
            }
        }

        if ($sumsText -notmatch '(?m)^([0-9a-fA-F]{64})\s+\*?windetox\.ps1\s*$') {
            throw "Could not parse expected SHA-256 hash for windetox.ps1 from SHA256SUMS.txt."
        }
        $expectedHash = $Matches[1].ToLowerInvariant()
        $actualHash   = (Get-FileHash -LiteralPath $tempPath -Algorithm SHA256).Hash.ToLowerInvariant()

        if ($actualHash -ne $expectedHash) {
            throw "SHA-256 checksum mismatch! Expected $expectedHash, got $actualHash."
        }

        Move-Item -LiteralPath $tempPath -Destination $targetPath -Force
    } finally {
        $ProgressPreference = $oldProgress
        if (Test-Path -LiteralPath $tempPath) {
            Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
        }
    }

    Write-Host ("WinDetox: Verified SHA-256 ({0}...) -> Launching..." -f $actualHash.Substring(0, 12)) -ForegroundColor Green
    try { Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force -ErrorAction SilentlyContinue } catch {}
    & $targetPath
}
