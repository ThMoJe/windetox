<#
.SYNOPSIS
    WinDetox - Zero-Bloat Update & Maintenance Script for Windows 11
.DESCRIPTION
    Zero-bloat, zero-third-party-module Windows 11 Update & Maintenance TUI using 100% built-in
    Windows APIs (OS + Drivers + Defender + Store + Office 365 + Dual-Scope WinGet + Safe Cleanup & Health).

    1. Up-front prerequisite check (safe elevation fallback + guided official WinGet / PowerShell 7 installer).
    2. Up-front 4-group interactive arrow-key checklist (Updates, Disk & Storage, System Health, Advanced).
    3. Unattended execution of all selected tasks with zero mid-run prompts and free-space reporting.
    4. WinDetox Maintenance Summary Report (console + log file) followed by Post-Run Additional Maintenance
       (interactive NTFS and DISM repair menus if corruption was found, and Reboot prompt when needed).
.EXAMPLE
    irm "https://windetox.thmoje.com" | iex
    Downloads, SHA-256-verifies, and launches the latest WinDetox release in one command.
.EXAMPLE
    .\windetox.ps1
    Launches WinDetox locally (automatically elevates to Administrator and switches to PowerShell 7 if installed).
.NOTES
    - Project: WinDetox - Zero-Bloat Update & Maintenance Script for Windows 11
    - Platform: Windows 11 (x64 and ARM64; PowerShell 5.1 and PowerShell 7+)
    - Logs: Saved in the same directory as the script (<COMPUTERNAME>_WinDetox_Log_<yyyyMMdd-HHmm>.txt)
    - License: MIT License - Copyright (c) 2026 WinDetox Contributors
#>
param (
    [Parameter(DontShow)]
    [switch]$SkipBootstrap,
    [Parameter(DontShow)]
    [switch]$SkipPwshHandoff,
    [Parameter(DontShow)]
    [string]$LogFilePath = "",
    [Parameter(DontShow)]
    [ValidateSet("None", "Pwsh", "Winget", "Both")]
    [string]$SimulateMissingPrereqs = "None"
)

# Build-time version stamp (replaced with CalVer tag e.g. "v2026.12.14" by GitHub Actions release.yml)
$ScriptVersion = "dev"

# ---------------------------------------------------------------------------
# WINDETOX IN-MEMORY (irm ... | iex) SELF-STAGING FALLBACK
# ---------------------------------------------------------------------------
if ([string]::IsNullOrWhiteSpace($PSCommandPath) -and [string]::IsNullOrWhiteSpace($MyInvocation.MyCommand.Path)) {
    & {
        $ErrorActionPreference = "Stop"
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

        $baseUrl    = "https://github.com/ThMoJe/windetox/releases/latest/download"
        $installDir = if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA "WinDetox" } else { Join-Path $env:TEMP "WinDetox" }
        New-Item -ItemType Directory -Path $installDir -Force | Out-Null

        $targetPath = Join-Path $installDir "windetox.ps1"
        $tempPath   = Join-Path $installDir ("windetox_download_" + [guid]::NewGuid().ToString("N") + ".tmp")

        Write-Host "WinDetox: Staging verified release locally for UAC elevation and PowerShell 7 handoff..." -ForegroundColor Cyan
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
    return
}

# ---------------------------------------------------------------------------
# WINDETOX SETUP & VARIABLES
# ---------------------------------------------------------------------------
$ErrorActionPreference = "Stop"
$ScriptPath = $PSScriptRoot
if (-not $ScriptPath) { $ScriptPath = Split-Path -Parent $MyInvocation.MyCommand.Path }
$LogFileResolution = $null
if (-not [string]::IsNullOrWhiteSpace($LogFilePath)) {
    $LogFile = $LogFilePath
} else {
    $LogFile = Join-Path -Path $ScriptPath -ChildPath ("{0}_WinDetox_Log_{1:yyyyMMdd-HHmm}.txt" -f $env:COMPUTERNAME, (Get-Date))
}
$Global:Results = @()
$Global:DismHealthState = $null
$Global:NtfsRepairQueue = @()
$Global:RebootReasons = @()
$Global:DefenderUpdatedByWu = $false

# ---------------------------------------------------------------------------
# HELPER: CONSOLE TITLE, WRITABLE LOG RESOLUTION, SINGLE-INSTANCE LOCK, & LOGGING
# ---------------------------------------------------------------------------
function Set-ConsoleWindowTitle {
    param ([string]$Title)
    try {
        if ($host -and $host.UI -and $host.UI.RawUI) {
            $host.UI.RawUI.WindowTitle = $Title
        }
    } catch {}
}

function Resolve-WritableLogFilePath {
    param (
        [string]$PreferredDir,
        [Parameter(Mandatory = $true)]
        [string]$FileName,
        [string[]]$FallbackDirs = @()
    )

    $candidates = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($PreferredDir)) {
        $candidates.Add($PreferredDir) | Out-Null
    }
    if ($FallbackDirs -and $FallbackDirs.Count -gt 0) {
        foreach ($d in $FallbackDirs) {
            if (-not [string]::IsNullOrWhiteSpace($d)) { $candidates.Add($d) | Out-Null }
        }
    } else {
        if ($env:LOCALAPPDATA) { $candidates.Add((Join-Path -Path $env:LOCALAPPDATA -ChildPath "WinDetox")) | Out-Null }
        if ($env:TEMP) { $candidates.Add($env:TEMP) | Out-Null }
    }

    $seen = @{}
    $ordered = @()
    foreach ($dir in $candidates) {
        $key = $dir.TrimEnd('\', '/').ToLowerInvariant()
        if (-not $seen.ContainsKey($key)) {
            $seen[$key] = $true
            $ordered += $dir
        }
    }

    $fallbackReason = ""
    $firstDir = if ($ordered.Count -gt 0) { $ordered[0] } else { "" }

    for ($i = 0; $i -lt $ordered.Count; $i++) {
        $dir = $ordered[$i]
        try {
            if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
                New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null
            }
            $candidatePath = Join-Path -Path $dir -ChildPath $FileName
            $fs = New-Object System.IO.FileStream($candidatePath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
            $fs.Dispose()
            return [PSCustomObject]@{
                LogPath        = $candidatePath
                UsedFallback   = ($i -gt 0)
                PreferredDir   = $firstDir
                FallbackReason = $fallbackReason
            }
        } catch {
            if ($i -eq 0) {
                $fallbackReason = $_.Exception.Message
            }
        }
    }

    $lastResortDir = if ($env:TEMP) { $env:TEMP } else { "." }
    return [PSCustomObject]@{
        LogPath        = (Join-Path -Path $lastResortDir -ChildPath $FileName)
        UsedFallback   = $true
        PreferredDir   = $firstDir
        FallbackReason = if ($fallbackReason) { $fallbackReason } else { "No writable log directory found." }
    }
}

function Enter-SingleInstanceLock {
    param (
        [string]$MutexName = "WinDetox_ActiveRun"
    )

    $candidateNames = @("Global\$MutexName", "Local\$MutexName")
    foreach ($fullName in $candidateNames) {
        $mutex = $null
        try {
            $mutex = New-Object System.Threading.Mutex($false, $fullName)
            $acquired = $false
            $wasAbandoned = $false
            try {
                $acquired = $mutex.WaitOne(0, $false)
            } catch [System.Threading.AbandonedMutexException] {
                $acquired = $true
                $wasAbandoned = $true
            }
            if (-not $acquired) {
                $mutex.Dispose()
                return [PSCustomObject]@{
                    Acquired     = $false
                    Mutex        = $null
                    Name         = $fullName
                    WasAbandoned = $false
                    ErrorMessage = ""
                }
            }
            return [PSCustomObject]@{
                Acquired     = $true
                Mutex        = $mutex
                Name         = $fullName
                WasAbandoned = $wasAbandoned
                ErrorMessage = ""
            }
        } catch [System.UnauthorizedAccessException] {
            if ($mutex) { try { $mutex.Dispose() } catch {} }
            continue
        } catch {
            if ($mutex) { try { $mutex.Dispose() } catch {} }
            if ($fullName -like "Global\*") { continue }
            return [PSCustomObject]@{
                Acquired     = $true
                Mutex        = $null
                Name         = $fullName
                WasAbandoned = $false
                ErrorMessage = $_.Exception.Message
            }
        }
    }

    return [PSCustomObject]@{
        Acquired     = $true
        Mutex        = $null
        Name         = ""
        WasAbandoned = $false
        ErrorMessage = "Mutex unavailable; continuing without lock."
    }
}

function Exit-SingleInstanceLock {
    param ([object]$LockState)
    if ($LockState -and $LockState.Mutex) {
        try { $LockState.Mutex.ReleaseMutex() } catch {}
        try { $LockState.Mutex.Dispose() } catch {}
        $LockState.Mutex = $null
    }
}

function Write-Log {
    param ([string]$Message, [string]$Type = "INFO")
    $TimeStamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $SingleLineMsg = if ($null -ne $Message) { ($Message -replace "(\r?\n)+", " | ").TrimEnd() } else { "" }
    $LogEntry = "[$TimeStamp] [$Type] $SingleLineMsg"
    Add-Content -Path $LogFile -Value $LogEntry -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------
# HELPER: TASK WRAPPER
# ---------------------------------------------------------------------------
function Invoke-MaintenanceTask {
    param (
        [string]$TaskName,
        [string]$EstTime,
        [ScriptBlock]$Action
    )

    $Stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $Global:CurrentTaskStatus = "Success"
    $Status = "Success"
    $ErrorMessage = ""

    # Visual header for the task
    Write-Host "`n--------------------------------------------------" -ForegroundColor Gray
    Write-Host " STARTING: $TaskName" -ForegroundColor Cyan
    Write-Host " ESTIMATED TIME: $EstTime" -ForegroundColor Gray
    Write-Host "--------------------------------------------------" -ForegroundColor Gray
    
    # Update PowerShell Window Title
    Set-ConsoleWindowTitle -Title "WinDetox: Running $TaskName..."

    Write-Log "Starting Task: $TaskName" "INFO"

    try {
        & $Action
        $Status = $Global:CurrentTaskStatus
    }
    catch {
        $Status = "Failed"
        $ErrorMessage = $_.Exception.Message
        Write-Host "FAILED: $ErrorMessage" -ForegroundColor Red
        Write-Log "Task Failed: $TaskName - $ErrorMessage" "ERROR"
    }

    $Stopwatch.Stop()
    $Duration = $Stopwatch.Elapsed.ToString("mm\:ss")
    
    $Global:Results += [PSCustomObject]@{
        Task     = $TaskName
        Status   = $Status
        Duration = $Duration
    }

    Write-Log "Finished Task: $TaskName (Status: $Status, Duration: $Duration)" "INFO"
}

# ---------------------------------------------------------------------------
# WINDETOX HELPER: WINGET PENDING UPGRADE SNAPSHOT & DUAL-SCOPE RUNNER
# ---------------------------------------------------------------------------
function Get-WingetUpgradeSnapshot {
    param (
        [Parameter(Mandatory = $true)]
        [string]$WingetPath,
        [ValidateSet("all", "machine", "user")]
        [string]$Scope = "all",
        [int]$TimeoutSeconds = 180
    )

    $scopeArg = if ($Scope -ne "all") { " --scope $Scope" } else { "" }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $WingetPath
    $psi.Arguments = "upgrade --include-unknown$scopeArg --accept-source-agreements --disable-interactivity"
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $proc.Start() | Out-Null

    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
    $stderrTask = $proc.StandardError.ReadToEndAsync()
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $nextHeartbeatSec = 30
    $timedOut = $false
    $stdout = ""
    $stderr = ""
    $exitCode = -1

    try {
        while (-not $proc.WaitForExit(1000)) {
            if ($sw.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
                $timedOut = $true
                try { $proc.Kill() } catch {}
                break
            }
            if ($sw.Elapsed.TotalSeconds -ge $nextHeartbeatSec) {
                Write-Host (" -> Still querying Winget upgrade catalog ({0}s elapsed)..." -f [int]$sw.Elapsed.TotalSeconds) -ForegroundColor Gray
                $nextHeartbeatSec += 30
            }
        }

        if ($timedOut) {
            return [PSCustomObject]@{
                ExitCode = -1
                TimedOut = $true
                Packages = @()
                Notices  = @()
                StdErr   = "Timed out after $TimeoutSeconds seconds."
            }
        }

        $stdout = if ($stdoutTask.Wait(5000)) { $stdoutTask.GetAwaiter().GetResult() } else { "" }
        $stderr = if ($stderrTask.Wait(5000)) { $stderrTask.GetAwaiter().GetResult() } else { "" }
        $exitCode = [int]$proc.ExitCode
    } finally {
        $sw.Stop()
        $proc.Dispose()
    }

    $cleanLines = @()
    foreach ($rawLine in ($stdout -split "`r?`n")) {
        $line = ($rawLine -split "`r")[-1]
        $line = [regex]::Replace($line, "\x1B\[[0-9;]*[A-Za-z]", "").TrimEnd()
        if ($line -match '^\s*[-\\|/]\s*$') { continue }
        $cleanLines += $line
    }

    $packages = @()
    $notices = @()
    $sepIndex = -1
    for ($i = 0; $i -lt $cleanLines.Count; $i++) {
        if ($cleanLines[$i] -match '^-{10,}$') {
            $sepIndex = $i
            break
        }
    }

    if ($sepIndex -ge 0) {
        for ($j = $sepIndex + 1; $j -lt $cleanLines.Count; $j++) {
            $row = $cleanLines[$j].Trim()
            if ([string]::IsNullOrWhiteSpace($row)) { break }
            if ($row -match '\.$') { break }

            if ($row -match '^(?<Name>.+?)\s+(?<Id>\S+)\s+(?<Version>(?:[<>]=?\s+)?\S+)\s+(?<Available>\S+)\s+(?<Source>\S+)$') {
                $src = $Matches['Source']
                if ($src -match '[.,;:]$') { break }
                $packages += [PSCustomObject]@{
                    Name      = $Matches['Name'].Trim()
                    Id        = $Matches['Id'].Trim()
                    Version   = $Matches['Version'].Trim()
                    Available = $Matches['Available'].Trim()
                    Source    = $src.Trim()
                }
            } else {
                break
            }
        }
    }

    foreach ($line in $cleanLines) {
        $trimmed = $line.Trim()
        if ($trimmed -match 'pins|explicit targeting') {
            $notices += $trimmed
        }
    }

    return [PSCustomObject]@{
        ExitCode = $exitCode
        TimedOut = $false
        Packages = $packages
        Notices  = $notices
        StdErr   = if ($stderr) { $stderr.Trim() } else { "" }
    }
}

function Invoke-WingetSourceRefresh {
    param (
        [Parameter(Mandatory = $true)]
        [string]$WingetPath,
        [int]$TimeoutSeconds = 120,
        [switch]$RunAsStandardUser
    )

    $refreshArgs = "source update --disable-interactivity"
    if ($RunAsStandardUser) {
        try {
            $timeoutMins = [Math]::Max(2, [int][Math]::Ceiling($TimeoutSeconds / 60.0))
            $res = Invoke-WingetAsStandardUser -WingetPath $WingetPath -WingetArgs $refreshArgs -TimeoutMinutes $timeoutMins
            if ($res.SkippedAsWarning) {
                return [PSCustomObject]@{
                    Success          = $false
                    TimedOut         = $false
                    ExitCode         = -1
                    StdErr           = $res.WarningMessage
                    SkippedAsWarning = $true
                }
            }
            return [PSCustomObject]@{
                Success          = ([int]$res.ExitCode -eq 0)
                TimedOut         = $false
                ExitCode         = [int]$res.ExitCode
                StdErr           = ""
                SkippedAsWarning = $false
            }
        } catch {
            return [PSCustomObject]@{
                Success          = $false
                TimedOut         = ($_.Exception.Message -match 'timed out')
                ExitCode         = -1
                StdErr           = $_.Exception.Message
                SkippedAsWarning = $false
            }
        }
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $WingetPath
    $psi.Arguments = $refreshArgs
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $proc.Start() | Out-Null

    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
    $stderrTask = $proc.StandardError.ReadToEndAsync()
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $timedOut = $false

    try {
        while (-not $proc.WaitForExit(1000)) {
            if ($sw.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
                $timedOut = $true
                try { $proc.Kill() } catch {}
                break
            }
        }
        if ($timedOut) {
            return [PSCustomObject]@{
                Success          = $false
                TimedOut         = $true
                ExitCode         = -1
                StdErr           = "winget source update timed out after $TimeoutSeconds seconds."
                SkippedAsWarning = $false
            }
        }
        $null = if ($stdoutTask.Wait(5000)) { $stdoutTask.GetAwaiter().GetResult() } else { "" }
        $stderrText = if ($stderrTask.Wait(5000)) { $stderrTask.GetAwaiter().GetResult() } else { "" }
        return [PSCustomObject]@{
            Success          = ([int]$proc.ExitCode -eq 0)
            TimedOut         = $false
            ExitCode         = [int]$proc.ExitCode
            StdErr           = if ($stderrText) { $stderrText.Trim() } else { "" }
            SkippedAsWarning = $false
        }
    } finally {
        $sw.Stop()
        $proc.Dispose()
    }
}

function New-WingetUserRunnerScript {
    param (
        [Parameter(Mandatory = $true)]
        [string]$WingetPath,
        [Parameter(Mandatory = $true)]
        [string]$WingetArgs,
        [Parameter(Mandatory = $true)]
        [string]$OutLogPath,
        [Parameter(Mandatory = $true)]
        [string]$ExitCodePath
    )

    $escWinget = $WingetPath.Replace("'", "''")
    $escArgs   = $WingetArgs.Replace("'", "''")
    $escOut    = $OutLogPath.Replace("'", "''")
    $escExit   = $ExitCodePath.Replace("'", "''")

    return @"
`$ErrorActionPreference = 'Continue'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
`$wingetPath = '$escWinget'
`$wingetArgs = '$escArgs'
`$outPath    = '$escOut'
`$exitPath   = '$escExit'
`$exitCode   = -1

try {
    `$psi = New-Object System.Diagnostics.ProcessStartInfo
    `$psi.FileName = `$wingetPath
    `$psi.Arguments = `$wingetArgs
    `$psi.UseShellExecute = `$false
    `$psi.RedirectStandardOutput = `$true
    `$psi.RedirectStandardError = `$true
    `$psi.CreateNoWindow = `$true
    `$psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    `$psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    `$proc = New-Object System.Diagnostics.Process
    `$proc.StartInfo = `$psi
    `$proc.Start() | Out-Null

    `$stderrTask = `$proc.StandardError.ReadToEndAsync()
    `$utf8NoBom = New-Object System.Text.UTF8Encoding(`$false)
    `$fs = New-Object System.IO.FileStream(`$outPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
    `$sw = New-Object System.IO.StreamWriter(`$fs, `$utf8NoBom)
    `$sw.AutoFlush = `$true

    try {
        while (`$null -ne (`$rawLine = `$proc.StandardOutput.ReadLine())) {
            `$line = (`$rawLine -split "``r")[-1]
            `$line = [regex]::Replace(`$line, "\x1B\[[0-9;]*[A-Za-z]", "").TrimEnd()
            if ([string]::IsNullOrWhiteSpace(`$line)) { continue }
            if (`$line -match '^\s*[-\\|/]\s*$') { continue }
            `$sw.WriteLine(`$line)
        }
        `$proc.WaitForExit()
        `$stderrText = `$stderrTask.GetAwaiter().GetResult()
        if (-not [string]::IsNullOrWhiteSpace(`$stderrText)) {
            foreach (`$eLine in (`$stderrText -split "``r?``n")) {
                if (-not [string]::IsNullOrWhiteSpace(`$eLine)) {
                    `$sw.WriteLine("[STDERR] " + `$eLine.Trim())
                }
            }
        }
        `$exitCode = [int]`$proc.ExitCode
    } finally {
        `$sw.Dispose()
        `$fs.Dispose()
        `$proc.Dispose()
    }
} catch {
    try {
        Add-Content -Path `$outPath -Value ("[RUNNER ERROR] " + `$_.Exception.Message) -Encoding UTF8 -ErrorAction SilentlyContinue
    } catch {}
    `$exitCode = -1
} finally {
    Set-Content -Path `$exitPath -Value ([string]`$exitCode) -Encoding ASCII -Force -ErrorAction SilentlyContinue
}
"@
}

function Read-IncrementalLogLines {
    param (
        [Parameter(Mandatory = $true)]
        [string]$FilePath,
        [Parameter(Mandatory = $true)]
        [ref]$Offset,
        [switch]$FlushRemainder
    )

    $lines = New-Object System.Collections.Generic.List[string]
    if (-not (Test-Path -LiteralPath $FilePath)) {
        return @()
    }

    try {
        $fs = New-Object System.IO.FileStream($FilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $len = [long]$fs.Length
            if ($len -lt [long]$Offset.Value) {
                $Offset.Value = [long]0
            }

            while ($true) {
                $avail = $len - [long]$Offset.Value
                if ($avail -le 0) { break }
                $toRead = [int][Math]::Min($avail, [long]1048576)
                $null = $fs.Seek([long]$Offset.Value, [System.IO.SeekOrigin]::Begin)
                $buf = New-Object byte[] $toRead
                $readBytes = $fs.Read($buf, 0, $toRead)
                if ($readBytes -le 0) { break }

                $consumeLen = 0
                if ($FlushRemainder) {
                    $consumeLen = $readBytes
                } else {
                    $lastNl = [Array]::LastIndexOf($buf, [byte]10, ($readBytes - 1), $readBytes)
                    if ($lastNl -ge 0) {
                        $consumeLen = $lastNl + 1
                    }
                }

                if ($consumeLen -le 0) { break }

                $startIdx = 0
                if ([long]$Offset.Value -eq 0 -and $consumeLen -ge 3 -and $buf[0] -eq 0xEF -and $buf[1] -eq 0xBB -and $buf[2] -eq 0xBF) {
                    $startIdx = 3
                }
                $chunkText = [System.Text.Encoding]::UTF8.GetString($buf, $startIdx, ($consumeLen - $startIdx))
                $Offset.Value = [long]$Offset.Value + [long]$consumeLen
                foreach ($ln in ($chunkText -split "`r?`n")) {
                    if (-not [string]::IsNullOrWhiteSpace($ln)) {
                        $lines.Add($ln) | Out-Null
                    }
                }
                if ($consumeLen -lt $readBytes) { break }
            }
        } finally {
            $fs.Dispose()
        }
    } catch {}

    return @($lines)
}

function Get-InteractiveDesktopUser {
    try {
        $currentSessionId = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
        $explorers = @(Get-CimInstance -ClassName Win32_Process -Filter "Name = 'explorer.exe' AND SessionId = $currentSessionId" -ErrorAction Stop)
        foreach ($exp in $explorers) {
            $owner = Invoke-CimMethod -InputObject $exp -MethodName GetOwner -ErrorAction SilentlyContinue
            if ($owner -and $owner.ReturnValue -eq 0 -and -not [string]::IsNullOrWhiteSpace($owner.User)) {
                if (-not [string]::IsNullOrWhiteSpace($owner.Domain)) {
                    return "$($owner.Domain)\$($owner.User)"
                }
                return "$($owner.User)"
            }
        }
    } catch {}
    return $null
}

function Invoke-WingetAsStandardUser {
    param (
        [Parameter(Mandatory = $true)]
        [string]$WingetPath,
        [Parameter(Mandatory = $true)]
        [string]$WingetArgs,
        [int]$TimeoutMinutes = 15
    )

    $currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    $desktopUser = Get-InteractiveDesktopUser
    if ($desktopUser -and ($desktopUser -ine $currentUser)) {
        $otsMsg = "Over-the-Shoulder UAC detected: elevated account ($currentUser) differs from signed-in desktop user ($desktopUser). User-scope WinGet packages belong to '$desktopUser'; run 'winget upgrade --all --scope user' directly in a non-elevated terminal as '$desktopUser'."
        return [PSCustomObject]@{
            ExitCode         = -1
            Lines            = @()
            SkippedAsWarning = $true
            WarningMessage   = $otsMsg
        }
    }

    $runId      = [Guid]::NewGuid().ToString("N").Substring(0, 12)
    $taskName   = "WinDetox_WingetUser_$runId"
    $runnerPath = Join-Path -Path $env:TEMP -ChildPath "windetox_winget_user_runner_$runId.ps1"
    $outPath    = Join-Path -Path $env:TEMP -ChildPath "windetox_winget_user_out_$runId.txt"
    $exitPath   = Join-Path -Path $env:TEMP -ChildPath "windetox_winget_user_exit_$runId.txt"

    $runnerCode = New-WingetUserRunnerScript -WingetPath $WingetPath -WingetArgs $WingetArgs -OutLogPath $outPath -ExitCodePath $exitPath
    $utf8NoBom  = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($runnerPath, $runnerCode, $utf8NoBom)

    $ts = $null
    $rootFolder = $null
    $registeredTask = $null
    $taskRegistered = $false

    $DrainOutput = {
        param([switch]$Flush)
        $offRef = [long]$script:wingetBytesRead
        $newLines = @(Read-IncrementalLogLines -FilePath $outPath -Offset ([ref]$offRef) -FlushRemainder:$Flush)
        $script:wingetBytesRead = $offRef
        foreach ($ln in $newLines) {
            Write-Host "  $ln" -ForegroundColor Gray
            $script:wingetStreamedLines += $ln
        }
    }

    $script:wingetBytesRead = [long]0
    $script:wingetStreamedLines = @()

    try {
        $ps51Exe = Join-Path -Path $env:SystemRoot -ChildPath "System32\WindowsPowerShell\v1.0\powershell.exe"

        $ts = New-Object -ComObject Schedule.Service
        $ts.Connect()
        $rootFolder = $ts.GetFolder("\")
        $taskDef = $ts.NewTask(0)
        $taskDef.RegistrationInfo.Description = "WinDetox temporary non-elevated Winget user-scope upgrade runner"
        $taskDef.Principal.UserId = $currentUser
        $taskDef.Principal.LogonType = 3 # TASK_LOGON_INTERACTIVE_TOKEN
        $taskDef.Principal.RunLevel = 0  # TASK_RUNLEVEL_LUA (Limited / Non-Elevated)
        $taskDef.Settings.Enabled = $true
        $taskDef.Settings.Hidden = $true
        $taskDef.Settings.DisallowStartIfOnBatteries = $false
        $taskDef.Settings.StopIfGoingOnBatteries = $false
        $taskDef.Settings.ExecutionTimeLimit = "PT30M"
        $taskDef.Settings.MultipleInstances = 2 # TASK_INSTANCES_IGNORE_NEW

        $action = $taskDef.Actions.Create(0) # TASK_ACTION_EXEC
        $action.Path = $ps51Exe
        $action.Arguments = "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$runnerPath`""

        try {
            # 6 = TASK_CREATE_OR_UPDATE, 3 = TASK_LOGON_INTERACTIVE_TOKEN
            $registeredTask = $rootFolder.RegisterTaskDefinition($taskName, $taskDef, 6, $currentUser, $null, 3)
            $taskRegistered = $true

            Write-Log "Launching non-elevated Scheduled Task '$taskName' as '$currentUser' (RunLevel: Limited)." "INFO"
            Write-Host " -> Running as standard user ($currentUser)..." -ForegroundColor Cyan
            $registeredTask.Run($null) | Out-Null
        } catch {
            $comHr = if ($_.Exception -and $null -ne $_.Exception.HResult) { "0x$(([int]$_.Exception.HResult).ToString('X8'))" } else { "" }
            $comMsg = $_.Exception.Message
            if ($comHr -in @("0x80070520", "0x80041316", "0x80070005", "0x80070534") -or $comMsg -match '0x80070520|0x80041316|no such logon session|interactive') {
                $targetHint = if ($desktopUser) { $desktopUser } else { "the signed-in desktop user" }
                $warnMsg = "Could not start non-elevated interactive task for '$currentUser' ($comHr): $comMsg. This commonly happens under Over-the-Shoulder UAC or remote sessions; run 'winget upgrade --all --scope user' directly in a non-elevated terminal as $targetHint."
                return [PSCustomObject]@{
                    ExitCode         = -1
                    Lines            = @()
                    SkippedAsWarning = $true
                    WarningMessage   = $warnMsg
                }
            }
            throw
        }

        $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
        $startGrace = (Get-Date).AddSeconds(5)
        $sawRunning = $false
        $timedOut = $false

        while ($true) {
            Start-Sleep -Milliseconds 300
            & $DrainOutput

            $state = [int]$registeredTask.State # 4 = TASK_STATE_RUNNING
            if ($state -eq 4) { $sawRunning = $true }

            if ((Test-Path -LiteralPath $exitPath) -and ($state -ne 4)) {
                break
            }
            if ($sawRunning -and ($state -ne 4)) {
                break
            }
            if ((-not $sawRunning) -and ((Get-Date) -ge $startGrace) -and ($state -ne 4)) {
                break
            }
            if ((Get-Date) -ge $deadline) {
                $timedOut = $true
                try { $registeredTask.Stop(0) } catch {}
                break
            }
        }

        # Final drain of any remaining output lines (flushing trailing partial lines)
        Start-Sleep -Milliseconds 200
        & $DrainOutput -Flush

        if ($timedOut) {
            throw "Non-elevated Winget User pass timed out after $TimeoutMinutes minutes."
        }

        $finalExitCode = -1
        if (Test-Path -LiteralPath $exitPath) {
            $rawCode = (Get-Content -LiteralPath $exitPath -Raw -ErrorAction SilentlyContinue)
            if ($rawCode -and $rawCode.Trim() -match '^-?\d+$') {
                $finalExitCode = [int]$rawCode.Trim()
            }
        } else {
            $finalExitCode = [int]$registeredTask.LastTaskResult
        }

        return [PSCustomObject]@{
            ExitCode         = $finalExitCode
            Lines            = @($script:wingetStreamedLines)
            SkippedAsWarning = $false
            WarningMessage   = ""
        }
    } finally {
        if ($taskRegistered -and $rootFolder) {
            try { $rootFolder.DeleteTask($taskName, 0) } catch {}
        }
        foreach ($tmpFile in @($runnerPath, $outPath, $exitPath)) {
            if ($tmpFile -and (Test-Path -LiteralPath $tmpFile)) {
                Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue
            }
        }
    }
}

function Invoke-WingetDirect {
    param (
        [Parameter(Mandatory = $true)]
        [string]$WingetPath,
        [Parameter(Mandatory = $true)]
        [string]$WingetArgs,
        [int]$TimeoutMinutes = 20
    )

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $WingetPath
    $psi.Arguments = $WingetArgs
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $proc.Start() | Out-Null

    $stderrTask = $proc.StandardError.ReadToEndAsync()
    $lines = New-Object System.Collections.Generic.List[string]
    $exitCode = -1
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    $timedOut = $false

    try {
        $readTask = $proc.StandardOutput.ReadLineAsync()
        while ($true) {
            if ($readTask.Wait(500)) {
                $rawLine = $readTask.GetAwaiter().GetResult()
                if ($null -eq $rawLine) { break }
                $line = ($rawLine -split "`r")[-1]
                $line = [regex]::Replace($line, "\x1B\[[0-9;]*[A-Za-z]", "").TrimEnd()
                if (-not [string]::IsNullOrWhiteSpace($line) -and ($line -notmatch '^\s*[-\\|/]\s*$')) {
                    Write-Host "  $line" -ForegroundColor Gray
                    $lines.Add($line) | Out-Null
                }
                $readTask = $proc.StandardOutput.ReadLineAsync()
            } elseif ((Get-Date) -ge $deadline) {
                $timedOut = $true
                try { $proc.Kill() } catch {}
                break
            }
        }

        if ($timedOut) {
            throw "Elevated Winget pass timed out after $TimeoutMinutes minutes."
        }

        while (-not $proc.WaitForExit(500)) {
            if ((Get-Date) -ge $deadline) {
                $timedOut = $true
                try { $proc.Kill() } catch {}
                throw "Elevated Winget pass timed out after $TimeoutMinutes minutes."
            }
        }

        $stderrText = if ($stderrTask.Wait(5000)) { $stderrTask.GetAwaiter().GetResult() } else { "" }
        if (-not [string]::IsNullOrWhiteSpace($stderrText)) {
            foreach ($eLine in ($stderrText -split "`r?`n")) {
                if (-not [string]::IsNullOrWhiteSpace($eLine)) {
                    $cleanErr = "[STDERR] " + $eLine.Trim()
                    Write-Host "  $cleanErr" -ForegroundColor DarkYellow
                    $lines.Add($cleanErr) | Out-Null
                }
            }
        }
        $exitCode = [int]$proc.ExitCode
    } finally {
        $proc.Dispose()
    }

    return [PSCustomObject]@{
        ExitCode = $exitCode
        Lines    = @($lines)
    }
}

function Get-WingetPortableModifiedPackageIds {
    param (
        [string[]]$OutputLines,
        [object[]]$PendingPackages = @()
    )

    $knownIdMap = @{}
    foreach ($pkg in @($PendingPackages)) {
        if ($pkg -and $pkg.Id) {
            $knownIdMap[$pkg.Id.ToLowerInvariant()] = [string]$pkg.Id
        }
    }

    $matchedIds = New-Object System.Collections.Generic.List[string]
    $seenIds    = @{}
    $currentId  = $null

    foreach ($rawLine in @($OutputLines)) {
        if ([string]::IsNullOrWhiteSpace($rawLine)) { continue }
        $line = $rawLine.Trim()

        $bracketMatches = [regex]::Matches($line, '\[([^\[\]\s]+)\]')
        if ($bracketMatches.Count -gt 0) {
            $matchedKnown = $null
            foreach ($bm in $bracketMatches) {
                $candidateKey = $bm.Groups[1].Value.ToLowerInvariant()
                if ($knownIdMap.ContainsKey($candidateKey)) {
                    $matchedKnown = $knownIdMap[$candidateKey]
                }
            }
            if ($matchedKnown) {
                $currentId = $matchedKnown
            } elseif ($knownIdMap.Count -eq 0 -and $line -match '^(?:\(\d+/\d+\)\s+)?Found\s+') {
                $currentId = $bracketMatches[$bracketMatches.Count - 1].Groups[1].Value
            } elseif ($line -match '^\(\d+/\d+\)\s+') {
                $currentId = $null
            }
        } elseif ($line -match '^\(\d+/\d+\)\s+') {
            $currentId = $null
        }

        $isPortableModified = (
            ($line -match '(?i)Unable to remove Portable package as it has been modified') -or
            (($line -match '(?i)\bPortable\b') -and ($line -match '(?i)\bmodifi') -and ($line -match '--force') -and ($line -notmatch '(?i)proceeding due to --force'))
        )

        if ($isPortableModified) {
            $targetId = $currentId
            if (-not $targetId -and @($PendingPackages).Count -eq 1 -and $PendingPackages[0].Id) {
                $targetId = [string]$PendingPackages[0].Id
            }
            if ($targetId) {
                $targetKey = $targetId.ToLowerInvariant()
                if (-not $seenIds.ContainsKey($targetKey)) {
                    $seenIds[$targetKey] = $true
                    $matchedIds.Add($targetId) | Out-Null
                }
            }
        }
    }

    return @($matchedIds)
}

function Invoke-WingetScopePass {
    param (
        [Parameter(Mandatory = $true)]
        [ValidateSet("machine", "user")]
        [string]$Scope,
        [Parameter(Mandatory = $true)]
        [string]$TaskName,
        [switch]$RunAsStandardUser
    )

    Invoke-MaintenanceTask -TaskName $TaskName -EstTime "2-8 Minutes" -Action {
        $wingetExe = Resolve-WingetExecutable
        if (-not $wingetExe) {
            Write-Log "Winget executable not found on system. Skipping $TaskName." "WARNING"
            Write-Host " -> Skipped: winget not found on system." -ForegroundColor Yellow
            $Global:CurrentTaskStatus = "Skipped"
            return
        }

        if ($RunAsStandardUser) {
            $elevatedUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
            $desktopUser = Get-InteractiveDesktopUser
            if ($desktopUser -and ($desktopUser -ine $elevatedUser)) {
                $otsMsg = "Over-the-Shoulder UAC detected: elevated account ($elevatedUser) differs from signed-in desktop user ($desktopUser). User-scope WinGet packages belong to '$desktopUser'; run 'winget upgrade --all --scope user' directly in a non-elevated terminal as '$desktopUser'."
                Write-Log "Winget ($Scope): $otsMsg" "WARNING"
                Write-Host " -> Warning: $otsMsg" -ForegroundColor Yellow
                $Global:CurrentTaskStatus = "Warning"
                return
            }
        }

        $NoUpgradeCodes = @(
            -1978335189, # 0x8A15002B: No applicable upgrade found
            -1978335212, # 0x8A150014: No installed package found matching input criteria
            -1978335174  # 0x8A15003A: Package already installed / no newer version
        )
        $RebootRequiredCodes = @(
            -1978334975, # 0x8A150101: Reboot required for install
            -1978334974  # 0x8A150102: Reboot required to finish
        )

        Write-Log "Checking available Winget upgrades (scope: $Scope)..." "INFO"
        Write-Host "Checking available Winget upgrades (scope: $Scope)..." -ForegroundColor Cyan
        $BeforeSnapshot = Get-WingetUpgradeSnapshot -WingetPath $wingetExe -Scope $Scope
        $BeforeCodeHex = "0x$(([int]$BeforeSnapshot.ExitCode).ToString('X8'))"

        if ($BeforeSnapshot.TimedOut -or ($BeforeSnapshot.ExitCode -ne 0 -and ($NoUpgradeCodes -notcontains $BeforeSnapshot.ExitCode))) {
            $failDetail = if ($BeforeSnapshot.TimedOut) { "timed out" } else { "exit code $($BeforeSnapshot.ExitCode) ($BeforeCodeHex)" }
            Write-Log "Initial Winget upgrade check ($Scope) failed ($failDetail). Running 1x 'winget source update' self-heal before retrying..." "WARNING"
            Write-Host " -> Winget catalog check failed ($failDetail). Refreshing Winget sources once and retrying..." -ForegroundColor Yellow

            $refreshResult = Invoke-WingetSourceRefresh -WingetPath $wingetExe -TimeoutSeconds 120 -RunAsStandardUser:$RunAsStandardUser
            if ($refreshResult.SkippedAsWarning) {
                Write-Log "Winget ($Scope): $($refreshResult.StdErr)" "WARNING"
                Write-Host " -> Warning: $($refreshResult.StdErr)" -ForegroundColor Yellow
                $Global:CurrentTaskStatus = "Warning"
                return
            }
            $refreshHex = "0x$(([int]$refreshResult.ExitCode).ToString('X8'))"
            Write-Log "Winget source refresh ($Scope) completed: Success=$($refreshResult.Success), TimedOut=$($refreshResult.TimedOut), ExitCode=$($refreshResult.ExitCode) ($refreshHex)." "INFO"

            $BeforeSnapshot = Get-WingetUpgradeSnapshot -WingetPath $wingetExe -Scope $Scope
            $BeforeCodeHex = "0x$(([int]$BeforeSnapshot.ExitCode).ToString('X8'))"
        }

        foreach ($notice in $BeforeSnapshot.Notices) {
            Write-Log "Winget notice ($Scope): $notice" "INFO"
        }

        if ($BeforeSnapshot.TimedOut) {
            throw "Winget upgrade check ($Scope) timed out even after refreshing Winget sources."
        }

        if ($BeforeSnapshot.ExitCode -ne 0 -and ($NoUpgradeCodes -notcontains $BeforeSnapshot.ExitCode)) {
            $errDetail = if ($BeforeSnapshot.StdErr) { " ($($BeforeSnapshot.StdErr))" } else { "" }
            throw "Winget upgrade check ($Scope) failed with exit code $($BeforeSnapshot.ExitCode) ($BeforeCodeHex)$errDetail"
        }

        $PendingBefore = @($BeforeSnapshot.Packages)
        if ($PendingBefore.Count -eq 0) {
            Write-Log "All Winget packages ($Scope scope) are already up to date (ExitCode: $($BeforeSnapshot.ExitCode) / $BeforeCodeHex)." "INFO"
            Write-Host " -> All $Scope-scope Winget apps are up to date." -ForegroundColor Green
            return
        }

        Write-Log "Found $($PendingBefore.Count) Winget upgrade(s) available ($Scope scope):" "INFO"
        foreach ($pkg in $PendingBefore) {
            Write-Log ("  Pending ($Scope): {0} ({1}) {2} -> {3} [{4}]" -f $pkg.Name, $pkg.Id, $pkg.Version, $pkg.Available, $pkg.Source) "INFO"
        }

        $WingetArgs = "upgrade --all --scope $Scope --include-unknown --silent --disable-interactivity --accept-source-agreements --accept-package-agreements"
        $contextLabel = if ($RunAsStandardUser) { "User/Non-Elevated" } else { "Admin/Elevated" }
        Write-Log "Running ($contextLabel): winget $WingetArgs" "INFO"

        if ($RunAsStandardUser) {
            $runResult = Invoke-WingetAsStandardUser -WingetPath $wingetExe -WingetArgs $WingetArgs
            if ($runResult.SkippedAsWarning) {
                Write-Log "Winget ($Scope): $($runResult.WarningMessage)" "WARNING"
                Write-Host " -> Warning: $($runResult.WarningMessage)" -ForegroundColor Yellow
                $Global:CurrentTaskStatus = "Warning"
                return
            }
        } else {
            $runResult = Invoke-WingetDirect -WingetPath $wingetExe -WingetArgs $WingetArgs
        }
        $ExitCode = [int]$runResult.ExitCode
        $RunOutputLines = @($runResult.Lines)

        $ExitCodeHex = "0x$($ExitCode.ToString('X8'))"
        Write-Log "Winget upgrade ($Scope / $contextLabel) completed with exit code $ExitCode ($ExitCodeHex)." "INFO"

        # Re-check pending upgrades for this scope to accurately log what succeeded vs. remained pending
        $AfterSnapshot = Get-WingetUpgradeSnapshot -WingetPath $wingetExe -Scope $Scope
        if ($AfterSnapshot.TimedOut) {
            if ($RebootRequiredCodes -contains $ExitCode) {
                $Global:RebootReasons += "Winget ($Scope) app upgrade requires a reboot"
            }
            Write-Log "Winget ($Scope) post-upgrade verification snapshot timed out (upgrade ExitCode: $ExitCode / $ExitCodeHex). Cannot confirm which packages completed." "WARNING"
            Write-Host " -> Warning: Winget ($Scope) post-upgrade check timed out (ExitCode: $ExitCodeHex). Check log or re-run to verify." -ForegroundColor Yellow
            $Global:CurrentTaskStatus = "Warning"
            return
        }
        $PendingAfter = @($AfterSnapshot.Packages)

        $AfterMap = @{}
        foreach ($pkg in $PendingAfter) {
            $AfterMap[$pkg.Id.ToLowerInvariant()] = $pkg
        }

        $Upgraded = @()
        $StillPending = @()
        foreach ($pkg in $PendingBefore) {
            $key = $pkg.Id.ToLowerInvariant()
            if (-not $AfterMap.ContainsKey($key) -or $AfterMap[$key].Version -ne $pkg.Version) {
                $Upgraded += $pkg
            } else {
                $StillPending += $pkg
            }
        }

        $RebootRequired = ($RebootRequiredCodes -contains $ExitCode)
        $ForceRetriedIds = @{}
        $ForceRecoveredCount = 0

        # Targeted --force retry ONLY for packages blocked by WinGet's modified portable package check
        $portableModifiedIds = @(Get-WingetPortableModifiedPackageIds -OutputLines $RunOutputLines -PendingPackages $PendingBefore)
        $ForceRetryPackages = @()
        if ($portableModifiedIds.Count -gt 0 -and $StillPending.Count -gt 0) {
            $modIdSet = @{}
            foreach ($mid in $portableModifiedIds) { $modIdSet[$mid.ToLowerInvariant()] = $true }
            foreach ($pkg in $StillPending) {
                if ($modIdSet.ContainsKey($pkg.Id.ToLowerInvariant())) {
                    $ForceRetryPackages += $pkg
                }
            }
        }

        if ($ForceRetryPackages.Count -gt 0) {
            Write-Log "Detected $($ForceRetryPackages.Count) modified portable package(s) blocked by WinGet safety check ($Scope scope); retrying individually with --force..." "INFO"
            Write-Host " -> Detected $($ForceRetryPackages.Count) modified portable package(s); retrying individually with --force..." -ForegroundColor Cyan

            $AllRetriesClean = $true
            $LastRetryExitCode = 0

            foreach ($pkg in $ForceRetryPackages) {
                $ForceRetriedIds[$pkg.Id.ToLowerInvariant()] = $true
                $retryArgs = "upgrade --id `"$($pkg.Id)`" --exact --scope $Scope --include-unknown --silent --disable-interactivity --accept-source-agreements --accept-package-agreements --force"
                Write-Log "Retrying modified portable package ($Scope / $contextLabel): winget $retryArgs" "INFO"
                Write-Host " -> Retrying $($pkg.Name) [$($pkg.Id)] with --force..." -ForegroundColor Cyan

                if ($RunAsStandardUser) {
                    $retryResult = Invoke-WingetAsStandardUser -WingetPath $wingetExe -WingetArgs $retryArgs
                    if ($retryResult.SkippedAsWarning) {
                        Write-Log "Winget ($Scope): $($retryResult.WarningMessage)" "WARNING"
                        Write-Host " -> Warning: $($retryResult.WarningMessage)" -ForegroundColor Yellow
                        $AllRetriesClean = $false
                        $LastRetryExitCode = -1
                        break
                    }
                } else {
                    $retryResult = Invoke-WingetDirect -WingetPath $wingetExe -WingetArgs $retryArgs
                }

                $retryExit = [int]$retryResult.ExitCode
                $retryHex = "0x$($retryExit.ToString('X8'))"
                Write-Log "Winget --force retry for $($pkg.Id) ($Scope) completed with exit code $retryExit ($retryHex)." "INFO"

                if ($RebootRequiredCodes -contains $retryExit) {
                    $RebootRequired = $true
                } elseif ($retryExit -ne 0 -and ($NoUpgradeCodes -notcontains $retryExit)) {
                    $AllRetriesClean = $false
                    $LastRetryExitCode = $retryExit
                }
            }

            # Re-snapshot pending upgrades after targeted --force retries
            $AfterSnapshot = Get-WingetUpgradeSnapshot -WingetPath $wingetExe -Scope $Scope
            if ($AfterSnapshot.TimedOut) {
                if ($RebootRequired) {
                    $Global:RebootReasons += "Winget ($Scope) app upgrade requires a reboot"
                }
                Write-Log "Winget ($Scope) post-retry verification snapshot timed out. Cannot confirm final package versions." "WARNING"
                Write-Host " -> Warning: Winget ($Scope) post-retry check timed out. Re-run to verify remaining upgrades." -ForegroundColor Yellow
                $Global:CurrentTaskStatus = "Warning"
                return
            }
            $PendingAfter = @($AfterSnapshot.Packages)

            $AfterMap = @{}
            foreach ($pkg in $PendingAfter) {
                $AfterMap[$pkg.Id.ToLowerInvariant()] = $pkg
            }

            $Upgraded = @()
            $StillPending = @()
            foreach ($pkg in $PendingBefore) {
                $key = $pkg.Id.ToLowerInvariant()
                if (-not $AfterMap.ContainsKey($key) -or $AfterMap[$key].Version -ne $pkg.Version) {
                    $Upgraded += $pkg
                    if ($ForceRetriedIds.ContainsKey($key)) { $ForceRecoveredCount++ }
                } else {
                    $StillPending += $pkg
                }
            }

            if (-not $RebootRequired -and $StillPending.Count -eq 0 -and $AllRetriesClean) {
                $ExitCode = 0
                $ExitCodeHex = "0x00000000"
            } elseif (-not $AllRetriesClean -and ($ExitCode -eq 0 -or ($NoUpgradeCodes -contains $ExitCode))) {
                $ExitCode = $LastRetryExitCode
                $ExitCodeHex = "0x$($ExitCode.ToString('X8'))"
            }
        }

        foreach ($pkg in $Upgraded) {
            $forceNote = if ($ForceRetriedIds.ContainsKey($pkg.Id.ToLowerInvariant())) { " [retried with --force]" } else { "" }
            Write-Log ("  Upgraded ($Scope): {0} ({1}) {2} -> {3}{4}" -f $pkg.Name, $pkg.Id, $pkg.Version, $pkg.Available, $forceNote) "SUCCESS"
        }
        foreach ($pkg in $StillPending) {
            $forceNote = if ($ForceRetriedIds.ContainsKey($pkg.Id.ToLowerInvariant())) { " [--force retry also failed]" } else { "" }
            Write-Log ("  Not upgraded / still pending ($Scope): {0} ({1}) {2} -> {3}{4}" -f $pkg.Name, $pkg.Id, $pkg.Version, $pkg.Available, $forceNote) "WARNING"
        }

        if ($RebootRequired) {
            Write-Log "Winget ($Scope) reported that a reboot is required to complete one or more upgrades ($ExitCodeHex)." "WARNING"
            Write-Host " -> Upgraded $($Upgraded.Count)/$($PendingBefore.Count) $Scope app(s). Reboot required to finish installation." -ForegroundColor Yellow
            $Global:RebootReasons += "Winget ($Scope) app upgrade requires a reboot"
            $Global:CurrentTaskStatus = "Warning"
            return
        }

        $IsCleanCode = ($ExitCode -eq 0) -or ($NoUpgradeCodes -contains $ExitCode)
        if ($IsCleanCode -and $StillPending.Count -eq 0) {
            $retrySummary = if ($ForceRecoveredCount -gt 0) { " ($ForceRecoveredCount retried with --force)" } else { "" }
            Write-Host " -> Successfully upgraded $($Upgraded.Count) $Scope-scope app(s)$retrySummary." -ForegroundColor Green
            return
        }

        if ($Upgraded.Count -gt 0 -or $IsCleanCode) {
            Write-Log "Winget ($Scope) finished with $($Upgraded.Count) upgraded and $($StillPending.Count) still pending (ExitCode: $ExitCode / $ExitCodeHex)." "WARNING"
            Write-Host " -> Warning: Upgraded $($Upgraded.Count)/$($PendingBefore.Count) $Scope app(s); $($StillPending.Count) still pending (ExitCode: $ExitCodeHex). Check log for details." -ForegroundColor Yellow
            $Global:CurrentTaskStatus = "Warning"
            return
        }

        throw "Winget ($Scope) failed to upgrade $($PendingBefore.Count) pending app(s) (ExitCode: $ExitCode / $ExitCodeHex)."
    }
}

# ---------------------------------------------------------------------------
# HELPER: CONSOLE LINE WIDTH CLAMPING & INTERACTIVE MENUS
# ---------------------------------------------------------------------------
function Format-ConsoleLine {
    param ([string]$Text)
    $width = 78
    try { $width = [Math]::Max(20, [Console]::WindowWidth - 2) } catch {}
    if ($null -eq $Text) { $Text = "" }
    if ($Text.Length -gt $width) {
        return $Text.Substring(0, $width - 3) + "..."
    }
    return $Text.PadRight($width)
}

function Clear-ConsoleInputBuffer {
    try {
        while ([Console]::KeyAvailable) {
            [Console]::ReadKey($true) | Out-Null
        }
    } catch {}
}

function Show-MaintenanceMenu {
    # Row definitions for the 4-group layout (22 rows total; fits inside a standard 30-row terminal):
    # - Group 1 (Updates): checked by default
    # - Group 2 (Disk & Storage): checked by default
    # - Group 3 (System Health): checked by default
    # - Group 4 (Advanced): unchecked by default
    $rows = @(
        [PSCustomObject]@{ Kind = "Group";     Key = "Updates";              Group = "Updates";      Parent = $null;           Checked = $true;  Default = $true;  Label = "GROUP: Updates" }
        [PSCustomObject]@{ Kind = "Task";      Key = "WindowsUpdate";        Group = "Updates";      Parent = $null;           Checked = $true;  Default = $true;  Label = "Windows Update (& Other Microsoft Products)" }
        [PSCustomObject]@{ Kind = "SubToggle"; Key = "WuDrivers";            Group = "Updates";      Parent = "WindowsUpdate"; Checked = $true;  Default = $true;  Label = "Drivers & BIOS/UEFI Firmware (automatic/recommended)" }
        [PSCustomObject]@{ Kind = "Task";      Key = "DefenderUpdates";      Group = "Updates";      Parent = $null;           Checked = $true;  Default = $true;  Label = "Microsoft Defender Definitions" }
        [PSCustomObject]@{ Kind = "Task";      Key = "StoreUpdates";         Group = "Updates";      Parent = $null;           Checked = $true;  Default = $true;  Label = "Microsoft Store Updates" }
        [PSCustomObject]@{ Kind = "Task";      Key = "OfficeUpdates";        Group = "Updates";      Parent = $null;           Checked = $true;  Default = $true;  Label = "Office 365 Updates" }
        [PSCustomObject]@{ Kind = "Task";      Key = "WingetUpdates";        Group = "Updates";      Parent = $null;           Checked = $true;  Default = $true;  Label = "3rd Party App Updates (Winget)" }
        [PSCustomObject]@{ Kind = "SubToggle"; Key = "WingetMachine";        Group = "Updates";      Parent = "WingetUpdates"; Checked = $true;  Default = $true;  Label = "Machine-scope apps (Admin: --scope machine)" }
        [PSCustomObject]@{ Kind = "SubToggle"; Key = "WingetUser";           Group = "Updates";      Parent = "WingetUpdates"; Checked = $true;  Default = $true;  Label = "User-scope & portable apps (User: --scope user)" }

        [PSCustomObject]@{ Kind = "Group";     Key = "DiskStorage";          Group = "DiskStorage";  Parent = $null;           Checked = $true;  Default = $true;  Label = "GROUP: Disk & Storage" }
        [PSCustomObject]@{ Kind = "Task";      Key = "DiskCleanup";          Group = "DiskStorage";  Parent = $null;           Checked = $true;  Default = $true;  Label = "Disk Cleanup (cleanmgr.exe - Windows system caches)" }
        [PSCustomObject]@{ Kind = "SubToggle"; Key = "CleanRecycleBin";      Group = "DiskStorage";  Parent = "DiskCleanup";   Checked = $true;  Default = $true;  Label = "Empty Recycle Bin" }
        [PSCustomObject]@{ Kind = "SubToggle"; Key = "CleanPreviousWindows"; Group = "DiskStorage";  Parent = "DiskCleanup";   Checked = $true;  Default = $true;  Label = "Remove Previous Windows Installations (Windows.old)" }
        [PSCustomObject]@{ Kind = "Task";      Key = "TempCacheSweep";       Group = "DiskStorage";  Parent = $null;           Checked = $true;  Default = $true;  Label = "Temp, WinGet & Cache Cleanup (24h temp + WU/DO cache)" }
        [PSCustomObject]@{ Kind = "Task";      Key = "SsdRetrim";            Group = "DiskStorage";  Parent = $null;           Checked = $true;  Default = $true;  Label = "SSD Re-TRIM Optimization (internal SSDs & thin VHDXs)" }

        [PSCustomObject]@{ Kind = "Group";     Key = "SystemHealth";         Group = "SystemHealth"; Parent = $null;           Checked = $true;  Default = $true;  Label = "GROUP: System Health" }
        [PSCustomObject]@{ Kind = "Task";      Key = "NtfsScan";             Group = "SystemHealth"; Parent = $null;           Checked = $true;  Default = $true;  Label = "Online NTFS Filesystem Scan (internal NTFS drives)" }
        [PSCustomObject]@{ Kind = "Task";      Key = "DismCheck";            Group = "SystemHealth"; Parent = $null;           Checked = $true;  Default = $true;  Label = "DISM Image Check (ScanHealth - repair offered after run)" }
        [PSCustomObject]@{ Kind = "Task";      Key = "SfcScan";              Group = "SystemHealth"; Parent = $null;           Checked = $true;  Default = $true;  Label = "System File Checker (SFC /scannow)" }

        [PSCustomObject]@{ Kind = "Group";     Key = "Advanced";             Group = "Advanced";     Parent = $null;           Checked = $false; Default = $false; Label = "GROUP: Advanced" }
        [PSCustomObject]@{ Kind = "Task";      Key = "WslUpdate";            Group = "Advanced";     Parent = $null;           Checked = $false; Default = $false; Label = "WSL Platform & Kernel Update (wsl --update)" }
        [PSCustomObject]@{ Kind = "Task";      Key = "WinSxsCleanup";        Group = "Advanced";     Parent = $null;           Checked = $false; Default = $false; Label = "WinSxS Component Store Cleanup (DISM Analyze + Cleanup)" }
    )

    $byKey = @{}
    foreach ($r in $rows) { $byKey[$r.Key] = $r }

    $cursor = 0
    $count = $rows.Count
    $statusNote = ""

    Write-Host ""
    Write-Host "Select the updates and maintenance tasks to run now:" -ForegroundColor Cyan
    Write-Host "BE PATIENT: Some tasks can take hours. If truly stuck, just reboot and run WinDetox again." -ForegroundColor Yellow
    Write-Host "Use " -NoNewline
    Write-Host "Up/Down" -ForegroundColor Yellow -NoNewline
    Write-Host " move, " -NoNewline
    Write-Host "Space" -ForegroundColor Yellow -NoNewline
    Write-Host " toggle, " -NoNewline
    Write-Host "A" -ForegroundColor Yellow -NoNewline
    Write-Host " All, " -NoNewline
    Write-Host "D" -ForegroundColor Yellow -NoNewline
    Write-Host " Default, " -NoNewline
    Write-Host "U" -ForegroundColor Yellow -NoNewline
    Write-Host " Updates, " -NoNewline
    Write-Host "N" -ForegroundColor Yellow -NoNewline
    Write-Host " None, " -NoNewline
    Write-Host "Enter" -ForegroundColor Green -NoNewline
    Write-Host " start, " -NoNewline
    Write-Host "Esc" -ForegroundColor Red -NoNewline
    Write-Host " cancel."
    Write-Host ""

    # Protect against small terminal buffers so SetCursorPosition never overflows
    $totalLines = $count + 2
    try {
        if ([Console]::BufferHeight -lt ($totalLines + 12)) {
            [Console]::BufferHeight = $totalLines + 14
        }
    } catch {}

    # Pre-allocate (totalLines - 1) newlines so last line stays inside BufferHeight without scrolling
    for ($l = 0; $l -lt ($totalLines - 1); $l++) { Write-Host "" }
    $maxSafeTop = [Math]::Max(0, [Console]::BufferHeight - $totalLines)
    $menuTop = [Math]::Min($maxSafeTop, [Math]::Max(0, [Console]::CursorTop - ($totalLines - 1)))

    $DrawMenu = {
        param([int]$Sel, [string]$Note)
        [Console]::SetCursorPosition(0, $menuTop)

        for ($i = 0; $i -lt $count; $i++) {
            $row = $rows[$i]
            $isSel = ($i -eq $Sel)
            $prefix = if ($isSel) { "> " } else { "  " }

            $mark = " "
            $indent = ""
            $isDimmed = $false

            if ($row.Kind -eq "Group") {
                $groupTasks = @($rows | Where-Object { $_.Kind -eq "Task" -and $_.Group -eq $row.Key })
                $checkedCount = @($groupTasks | Where-Object { $_.Checked }).Count
                if ($checkedCount -eq $groupTasks.Count -and $groupTasks.Count -gt 0) {
                    $mark = "x"
                } elseif ($checkedCount -gt 0) {
                    $mark = "-"
                } else {
                    $mark = " "
                }
                $indent = ""
            } elseif ($row.Kind -eq "Task") {
                $mark = if ($row.Checked) { "x" } else { " " }
                $indent = "    "
            } else {
                $parentRow = $byKey[$row.Parent]
                $mark = if ($row.Checked) { "x" } else { " " }
                $indent = "        "
                if (-not $parentRow.Checked) {
                    $isDimmed = $true
                }
            }

            $suffix = if ($isDimmed) { " (inactive)" } else { "" }
            $rawLine = "{0}{1}[{2}] {3}{4}" -f $prefix, $indent, $mark, $row.Label, $suffix
            $padded = Format-ConsoleLine -Text $rawLine

            if ($isSel) {
                Write-Host $padded -ForegroundColor Black -BackgroundColor Cyan -NoNewline
                Write-Host ""
            } elseif ($row.Kind -eq "Group") {
                Write-Host $padded -ForegroundColor White
            } elseif ($isDimmed) {
                Write-Host $padded -ForegroundColor DarkGray
            } elseif ($row.Checked) {
                Write-Host $padded -ForegroundColor Gray
            } else {
                Write-Host $padded -ForegroundColor DarkGray
            }
        }

        Write-Host (Format-ConsoleLine -Text "")
        if ($Note) {
            Write-Host (Format-ConsoleLine -Text "  $Note") -ForegroundColor Yellow -NoNewline
        } else {
            $selectedTasks = @($rows | Where-Object { $_.Kind -eq "Task" -and $_.Checked }).Count
            Write-Host (Format-ConsoleLine -Text "  Selected tasks: $selectedTasks   (Press Enter to start semi-unattended run)") -ForegroundColor DarkCyan -NoNewline
        }
    }

    $prevCursorVisible = $true
    try {
        $prevCursorVisible = [Console]::CursorVisible
        [Console]::CursorVisible = $false
    } catch {}

    try {
        & $DrawMenu -Sel $cursor -Note $statusNote
        Clear-ConsoleInputBuffer

        while ($true) {
            $key = [Console]::ReadKey($true)
            $statusNote = ""

            switch ($key.Key) {
                'UpArrow' {
                    $cursor = ($cursor - 1 + $count) % $count
                }
                'DownArrow' {
                    $cursor = ($cursor + 1) % $count
                }
                'Spacebar' {
                    $row = $rows[$cursor]
                    if ($row.Kind -eq "Group") {
                        $groupTasks = @($rows | Where-Object { $_.Kind -eq "Task" -and $_.Group -eq $row.Key })
                        $allChecked = (@($groupTasks | Where-Object { $_.Checked }).Count -eq $groupTasks.Count)
                        $newVal = -not $allChecked
                        foreach ($t in $groupTasks) { $t.Checked = $newVal }
                        if ($newVal -and $row.Key -eq "Updates" -and (-not $byKey["WingetMachine"].Checked) -and (-not $byKey["WingetUser"].Checked)) {
                            $byKey["WingetMachine"].Checked = $true
                            $byKey["WingetUser"].Checked = $true
                        }
                    } elseif ($row.Kind -eq "Task") {
                        $row.Checked = -not $row.Checked
                        if ($row.Key -eq "WingetUpdates" -and $row.Checked -and (-not $byKey["WingetMachine"].Checked) -and (-not $byKey["WingetUser"].Checked)) {
                            $byKey["WingetMachine"].Checked = $true
                            $byKey["WingetUser"].Checked = $true
                        }
                    } elseif ($row.Kind -eq "SubToggle") {
                        $parentRow = $byKey[$row.Parent]
                        if (-not $parentRow.Checked) {
                            $parentRow.Checked = $true
                            $row.Checked = $true
                        } else {
                            $row.Checked = -not $row.Checked
                            # Auto-uncheck WingetUpdates if both of its scope sub-toggles are turned off
                            if ($row.Parent -eq "WingetUpdates" -and (-not $byKey["WingetMachine"].Checked) -and (-not $byKey["WingetUser"].Checked)) {
                                $parentRow.Checked = $false
                            }
                        }
                    }
                }
                'A' {
                    foreach ($r in $rows) {
                        if ($r.Kind -eq "Task") { $r.Checked = $true }
                    }
                    if ((-not $byKey["WingetMachine"].Checked) -and (-not $byKey["WingetUser"].Checked)) {
                        $byKey["WingetMachine"].Checked = $true
                        $byKey["WingetUser"].Checked = $true
                    }
                }
                'D' {
                    foreach ($r in $rows) {
                        if ($r.Kind -ne "Group") { $r.Checked = $r.Default }
                    }
                }
                'U' {
                    foreach ($r in $rows) {
                        if ($r.Kind -eq "Task") {
                            $r.Checked = ($r.Group -eq "Updates")
                        }
                    }
                    if ((-not $byKey["WingetMachine"].Checked) -and (-not $byKey["WingetUser"].Checked)) {
                        $byKey["WingetMachine"].Checked = $true
                        $byKey["WingetUser"].Checked = $true
                    }
                }
                'N' {
                    foreach ($r in $rows) {
                        if ($r.Kind -eq "Task") { $r.Checked = $false }
                    }
                }
                'Enter' {
                    $anySelected = (@($rows | Where-Object { $_.Kind -eq "Task" -and $_.Checked }).Count -gt 0)
                    if (-not $anySelected) {
                        $statusNote = "Please select at least one task, or press Esc to cancel."
                    } else {
                        $endRow = [Math]::Min($menuTop + $totalLines - 1, [Math]::Max(0, [Console]::BufferHeight - 1))
                        [Console]::SetCursorPosition(0, $endRow)
                        Write-Host ""
                        Write-Host ""
                        $wuEnabled = $byKey["WindowsUpdate"].Checked
                        $wgEnabled = $byKey["WingetUpdates"].Checked
                        $dcEnabled = $byKey["DiskCleanup"].Checked
                        return [PSCustomObject]@{
                            WindowsUpdate        = $wuEnabled
                            WuDrivers            = ($wuEnabled -and $byKey["WuDrivers"].Checked)
                            DefenderUpdates      = $byKey["DefenderUpdates"].Checked
                            StoreUpdates         = $byKey["StoreUpdates"].Checked
                            OfficeUpdates        = $byKey["OfficeUpdates"].Checked
                            WingetUpdates        = $wgEnabled
                            WingetMachine        = ($wgEnabled -and $byKey["WingetMachine"].Checked)
                            WingetUser           = ($wgEnabled -and $byKey["WingetUser"].Checked)
                            DiskCleanup          = $dcEnabled
                            CleanRecycleBin      = ($dcEnabled -and $byKey["CleanRecycleBin"].Checked)
                            CleanPreviousWindows = ($dcEnabled -and $byKey["CleanPreviousWindows"].Checked)
                            TempCacheSweep       = $byKey["TempCacheSweep"].Checked
                            SsdRetrim            = $byKey["SsdRetrim"].Checked
                            NtfsScan             = $byKey["NtfsScan"].Checked
                            DismCheck            = $byKey["DismCheck"].Checked
                            SfcScan              = $byKey["SfcScan"].Checked
                            WslUpdate            = $byKey["WslUpdate"].Checked
                            WinSxsCleanup        = $byKey["WinSxsCleanup"].Checked
                        }
                    }
                }
                'Escape' {
                    $endRow = [Math]::Min($menuTop + $totalLines - 1, [Math]::Max(0, [Console]::BufferHeight - 1))
                    [Console]::SetCursorPosition(0, $endRow)
                    Write-Host ""
                    Write-Host ""
                    return $null
                }
            }

            & $DrawMenu -Sel $cursor -Note $statusNote
        }
    } finally {
        try { [Console]::CursorVisible = $prevCursorVisible } catch {}
    }
}

function Show-ChoiceMenu {
    param (
        [Parameter(Mandatory = $true)]
        [string]$Title,
        [string]$Subtitle = "",
        [Parameter(Mandatory = $true)]
        [object[]]$Options,
        [int]$InitialIndex = 0
    )

    $count = $Options.Count
    if ($count -eq 0) { return $null }
    $selected = [Math]::Max(0, [Math]::Min($InitialIndex, $count - 1))

    Write-Host ""
    Write-Host $Title -ForegroundColor Cyan
    if ($Subtitle) {
        Write-Host $Subtitle -ForegroundColor Gray
    }
    Write-Host "Use " -NoNewline
    Write-Host "Up/Down" -ForegroundColor Yellow -NoNewline
    Write-Host " to move, " -NoNewline
    Write-Host "Enter" -ForegroundColor Green -NoNewline
    Write-Host " (or 1-$count) to select, " -NoNewline
    Write-Host "Esc" -ForegroundColor Red -NoNewline
    Write-Host " to cancel."
    Write-Host ""

    $prevCursorVisible = $true
    try {
        $linesPerItem = 2
        $totalLines = $count * $linesPerItem
        for ($l = 0; $l -lt ($totalLines - 1); $l++) { Write-Host "" }
        $menuTop = [Math]::Max(0, [Console]::CursorTop - ($totalLines - 1))

        $DrawChoices = {
            param([int]$Sel)
            [Console]::SetCursorPosition(0, $menuTop)
            for ($i = 0; $i -lt $count; $i++) {
                $opt = $Options[$i]
                $prefix = if ($i -eq $Sel) { "> " } else { "  " }
                $mainLine = Format-ConsoleLine -Text ("{0}{1}. {2}" -f $prefix, ($i + 1), $opt.Label)
                if ($i -eq $Sel) {
                    Write-Host $mainLine -ForegroundColor Black -BackgroundColor Cyan -NoNewline
                    Write-Host ""
                } else {
                    Write-Host $mainLine -ForegroundColor White
                }
                $descText = if ($opt.Description) { "     $($opt.Description)" } else { "" }
                if ($i -eq ($count - 1)) {
                    Write-Host (Format-ConsoleLine -Text $descText) -ForegroundColor DarkGray -NoNewline
                } else {
                    Write-Host (Format-ConsoleLine -Text $descText) -ForegroundColor DarkGray
                }
            }
        }

        $MoveBelowChoices = {
            $endRow = [Math]::Min($menuTop + $totalLines - 1, [Math]::Max(0, [Console]::BufferHeight - 1))
            [Console]::SetCursorPosition(0, $endRow)
            Write-Host ""
            Write-Host ""
        }

        try {
            $prevCursorVisible = [Console]::CursorVisible
            [Console]::CursorVisible = $false
        } catch {}

        & $DrawChoices -Sel $selected
        # Flush any buffered keypresses from long-running tasks before accepting user input
        Clear-ConsoleInputBuffer

        while ($true) {
            $key = [Console]::ReadKey($true)
            switch ($key.Key) {
                'UpArrow' {
                    $selected = ($selected - 1 + $count) % $count
                    & $DrawChoices -Sel $selected
                }
                'DownArrow' {
                    $selected = ($selected + 1) % $count
                    & $DrawChoices -Sel $selected
                }
                'Enter' {
                    & $MoveBelowChoices
                    return $Options[$selected].Key
                }
                'Escape' {
                    & $MoveBelowChoices
                    return $null
                }
                default {
                    $ch = $key.KeyChar
                    if ($ch -match '^[1-9]$') {
                        $numIdx = [int][string]$ch - 1
                        if ($numIdx -ge 0 -and $numIdx -lt $count) {
                            & $MoveBelowChoices
                            return $Options[$numIdx].Key
                        }
                    }
                }
            }
        }
    } catch {
        # Fallback to plain numbered Read-Host prompt if console cursor API fails
        Write-Log "Show-ChoiceMenu interactive rendering failed ($($_.Exception.Message)); falling back to numbered prompt." "WARNING"
        Write-Host ""
        for ($i = 0; $i -lt $count; $i++) {
            $opt = $Options[$i]
            Write-Host ("  {0}. {1}" -f ($i + 1), $opt.Label) -ForegroundColor White
            if ($opt.Description) {
                Write-Host ("     {0}" -f $opt.Description) -ForegroundColor DarkGray
            }
        }
        Clear-ConsoleInputBuffer
        while ($true) {
            $rawChoice = Read-Host "Enter choice (1-$count, or 0 to cancel) [default: $($selected + 1)]"
            if ([string]::IsNullOrWhiteSpace($rawChoice)) {
                return $Options[$selected].Key
            }
            if ($rawChoice.Trim() -eq "0") {
                return $null
            }
            if ($rawChoice.Trim() -match '^\d+$') {
                $idx = [int]$rawChoice.Trim() - 1
                if ($idx -ge 0 -and $idx -lt $count) {
                    return $Options[$idx].Key
                }
            }
            Write-Host "Invalid choice. Please enter a number between 1 and $count (or 0 to cancel)." -ForegroundColor Yellow
        }
    } finally {
        try { [Console]::CursorVisible = $prevCursorVisible } catch {}
    }
}

# ---------------------------------------------------------------------------
# WINDETOX HELPER: DISK CLEANUP VOLUMECACHES PLANNER
# ---------------------------------------------------------------------------
function Get-VolumeCachePlan {
    param (
        [string[]]$KeyNames,
        [bool]$CleanRecycleBin,
        [bool]$CleanPreviousWindows
    )

    # DownloadsFolder handler was deprecated/disabled by Microsoft in Windows 10 2004+;
    # always force StateFlags1337 = 0 so stale values never remain in the registry.
    $AlwaysExcludedKeys  = @("DownloadsFolder")
    $RecycleBinKeys      = @("Recycle Bin")
    $PreviousWindowsKeys = @("Previous Installations", "Windows ESD installation files", "Upgrade Discarded Files")

    $plan = @()
    foreach ($name in $KeyNames) {
        if ($AlwaysExcludedKeys -contains $name) {
            $val = 0
            $cat = "AlwaysExcluded"
        } elseif ($RecycleBinKeys -contains $name) {
            $val = if ($CleanRecycleBin) { 2 } else { 0 }
            $cat = "RecycleBin"
        } elseif ($PreviousWindowsKeys -contains $name) {
            $val = if ($CleanPreviousWindows) { 2 } else { 0 }
            $cat = "PreviousWindows"
        } else {
            $val = 2
            $cat = "Standard"
        }

        $plan += [PSCustomObject]@{
            KeyName    = $name
            Category   = $cat
            StateValue = $val
        }
    }
    return $plan
}

# ---------------------------------------------------------------------------
# HELPERS: FREE SPACE, STORAGE DISCOVERY, SAFE TEMP SWEEP, WSL, MU, & WINSXS
# ---------------------------------------------------------------------------
function Get-SystemDriveFreeBytes {
    try {
        $driveRoot = if ($env:SystemDrive) { $env:SystemDrive.TrimEnd('\') + '\' } else { 'C:\' }
        $di = New-Object System.IO.DriveInfo($driveRoot)
        return [int64]$di.AvailableFreeSpace
    } catch {
        try {
            $dl = if ($env:SystemDrive) { $env:SystemDrive.TrimEnd(':') } else { 'C' }
            $psd = Get-PSDrive -Name $dl -ErrorAction Stop
            return [int64]$psd.Free
        } catch {
            return $null
        }
    }
}

function Format-ByteSize {
    param ([int64]$Bytes)
    $abs = [Math]::Abs($Bytes)
    if ($abs -ge 1GB) { return ("{0:N2} GB" -f ($Bytes / 1GB)) }
    if ($abs -ge 1MB) { return ("{0:N1} MB" -f ($Bytes / 1MB)) }
    if ($abs -ge 1KB) { return ("{0:N0} KB" -f ($Bytes / 1KB)) }
    return ("{0} B" -f $Bytes)
}

function Format-FreeSpaceDelta {
    param (
        [Nullable[int64]]$BeforeBytes,
        [Nullable[int64]]$AfterBytes
    )
    if ($null -eq $BeforeBytes -or $null -eq $AfterBytes) {
        return "Unavailable"
    }
    $delta = $AfterBytes - $BeforeBytes
    if ($delta -le 0) {
        return ("{0:N1} MB (within normal background OS activity)" -f 0)
    }
    return (Format-ByteSize -Bytes $delta)
}

function Get-InternalFixedVolumes {
    $externalBuses = @("USB", "SD", "MMC", "1394")
    $sysDrive = if ($env:SystemDrive) { $env:SystemDrive.TrimEnd('\') } else { "C:" }

    $physMap = @{}
    try {
        foreach ($pd in @(Get-PhysicalDisk -ErrorAction SilentlyContinue)) {
            if ($null -ne $pd.DeviceId) {
                $physMap["$($pd.DeviceId)"] = $pd
            }
        }
    } catch {}

    $results = @()
    $volumes = @(Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter -and $_.DriveType -eq "Fixed" })

    foreach ($vol in $volumes) {
        $dl = "$($vol.DriveLetter)"
        $part = $null
        $disk = $null
        $phys = $null

        try { $part = Get-Partition -DriveLetter $dl -ErrorAction SilentlyContinue | Select-Object -First 1 } catch {}
        if ($part) {
            try { $disk = Get-Disk -Number $part.DiskNumber -ErrorAction SilentlyContinue | Select-Object -First 1 } catch {}
            $devKey = "$($part.DiskNumber)"
            if ($physMap.ContainsKey($devKey)) { $phys = $physMap[$devKey] }
        }

        $busType = if ($disk -and $disk.BusType) { "$($disk.BusType)" } elseif ($phys -and $phys.BusType) { "$($phys.BusType)" } else { "Unknown" }
        if ($externalBuses -contains $busType) { continue }

        $friendlyName = if ($disk -and $disk.FriendlyName) { "$($disk.FriendlyName)" } else { "" }
        $diskLocation = if ($disk -and $disk.Location) { "$($disk.Location)" } else { "" }
        $provType     = if ($disk -and $disk.ProvisioningType) { "$($disk.ProvisioningType)" } else { "Unknown" }
        $mediaType    = if ($phys -and $phys.MediaType) { "$($phys.MediaType)" } else { "Unspecified" }
        $isVhdx       = ($busType -eq "File Backed Virtual") -or ($friendlyName -match 'Virtual Disk') -or ($diskLocation -match '\.vhdx?$')
        $isSysDrive   = ("${dl}:" -ieq $sysDrive)

        $results += [PSCustomObject]@{
            DriveLetter      = $dl
            Label            = if ($vol.FileSystemLabel) { "$($vol.FileSystemLabel)" } else { "" }
            FileSystemType   = if ($vol.FileSystemType) { "$($vol.FileSystemType)" } else { "Unknown" }
            DiskNumber       = if ($part) { [int]$part.DiskNumber } else { -1 }
            BusType          = $busType
            ProvisioningType = $provType
            MediaType        = $mediaType
            IsVirtualVhdx    = $isVhdx
            IsSystemDrive    = $isSysDrive
        }
    }

    # Order thin/virtual VHDX drives before physical host SSDs so freed VHDX slabs propagate down in one pass
    return @($results | Sort-Object `
        @{ Expression = { $_.IsVirtualVhdx }; Descending = $true }, `
        @{ Expression = { $_.IsSystemDrive }; Descending = $true }, `
        @{ Expression = { $_.DriveLetter };   Ascending  = $true })
}

function Invoke-SafeFolderSweep {
    param (
        [Parameter(Mandatory = $true)]
        [string]$Path,
        [Nullable[datetime]]$OlderThan = $null,
        [string[]]$ExcludeSubdirNames = @(),
        [string[]]$ProtectedNamePatterns = @('^windetox_', '^WinDetox_', '^WINDETOX_', '^winget_user_', '^MaintBootstrap_')
    )

    $deletedFiles   = 0
    $deletedDirs    = 0
    $deletedBytes   = [int64]0
    $skippedLocked  = 0
    $skippedRecent  = 0
    $skippedReparse = 0

    if ([string]::IsNullOrWhiteSpace($Path) -or (-not (Test-Path -LiteralPath $Path))) {
        return [PSCustomObject]@{
            Path           = $Path
            Exists         = $false
            DeletedFiles   = 0
            DeletedDirs    = 0
            DeletedBytes   = [int64]0
            SkippedLocked  = 0
            SkippedRecent  = 0
            SkippedReparse = 0
        }
    }

    $rootInfo = New-Object System.IO.DirectoryInfo($Path)
    if (($rootInfo.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        return [PSCustomObject]@{
            Path           = $Path
            Exists         = $true
            DeletedFiles   = 0
            DeletedDirs    = 0
            DeletedBytes   = [int64]0
            SkippedLocked  = 0
            SkippedRecent  = 0
            SkippedReparse = 1
        }
    }

    $isProtectedName = {
        param([string]$ItemName)
        foreach ($pat in $ProtectedNamePatterns) {
            if ($ItemName -match $pat) { return $true }
        }
        return $false
    }

    $queue = New-Object System.Collections.Generic.Queue[System.IO.DirectoryInfo]
    $visitedDirs = New-Object System.Collections.Generic.List[object]
    $queue.Enqueue($rootInfo)

    while ($queue.Count -gt 0) {
        $dir = $queue.Dequeue()

        $files = @()
        try { $files = $dir.GetFiles() } catch { $skippedLocked++; continue }

        foreach ($file in $files) {
            if (($file.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                $skippedReparse++
                continue
            }
            if (& $isProtectedName -ItemName $file.Name) {
                continue
            }
            if ($null -ne $OlderThan -and $file.LastWriteTime -ge $OlderThan) {
                $skippedRecent++
                continue
            }

            $fileLen = [int64]0
            try { $fileLen = $file.Length } catch {}

            try {
                if ($file.IsReadOnly) {
                    $file.IsReadOnly = $false
                }
                $file.Delete()
                $deletedFiles++
                $deletedBytes += $fileLen
            } catch {
                $skippedLocked++
            }
        }

        $subDirs = @()
        try { $subDirs = $dir.GetDirectories() } catch { $skippedLocked++; continue }

        foreach ($sub in $subDirs) {
            # Never traverse into NTFS junctions or symlinks
            if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                $skippedReparse++
                continue
            }
            if (& $isProtectedName -ItemName $sub.Name) {
                continue
            }
            if ($dir.FullName -ieq $rootInfo.FullName -and ($ExcludeSubdirNames -contains $sub.Name)) {
                continue
            }
            $queue.Enqueue($sub)
            # Capture LastWriteTime before child deletions update NTFS directory timestamps
            $visitedDirs.Add([PSCustomObject]@{ Info = $sub; OrigLastWrite = $sub.LastWriteTime })
        }
    }

    # Remove empty subdirectories strictly bottom-up
    foreach ($entry in ($visitedDirs | Sort-Object { $_.Info.FullName.Length } -Descending)) {
        $d = $entry.Info
        try {
            if (-not (Test-Path -LiteralPath $d.FullName)) { continue }
            if ($null -ne $OlderThan -and $entry.OrigLastWrite -ge $OlderThan) { continue }
            if ($d.GetFileSystemInfos().Count -eq 0) {
                if (($d.Attributes -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {
                    $d.Attributes = ($d.Attributes -band (-bnot [System.IO.FileAttributes]::ReadOnly))
                }
                $d.Delete($false)
                $deletedDirs++
            }
        } catch {
            $skippedLocked++
        }
    }

    return [PSCustomObject]@{
        Path           = $Path
        Exists         = $true
        DeletedFiles   = $deletedFiles
        DeletedDirs    = $deletedDirs
        DeletedBytes   = $deletedBytes
        SkippedLocked  = $skippedLocked
        SkippedRecent  = $skippedRecent
        SkippedReparse = $skippedReparse
    }
}

function Get-WuDownloadCacheCleanupPolicy {
    param (
        [bool]$ServicingRebootPending,
        [string]$ServicingRebootSummary = "",
        [string]$WindowsUpdateTaskStatus = "",
        [datetime]$Cutoff24h = (Get-Date).AddHours(-24)
    )

    if ($ServicingRebootPending) {
        $why = if (-not [string]::IsNullOrWhiteSpace($ServicingRebootSummary)) {
            "pending Windows servicing reboot ($ServicingRebootSummary)"
        } else {
            "pending Windows servicing reboot"
        }
        return [PSCustomObject]@{
            AllowCleanup = $false
            OlderThan    = $null
            ModeLabel    = "Skipped"
            Reason       = $why
        }
    }

    if ($WindowsUpdateTaskStatus -in @("Warning", "Failed")) {
        return [PSCustomObject]@{
            AllowCleanup = $false
            OlderThan    = $null
            ModeLabel    = "Skipped"
            Reason       = "Windows Update ended with status '$WindowsUpdateTaskStatus'; preserving downloaded payloads for retry"
        }
    }

    if ($WindowsUpdateTaskStatus -eq "Success") {
        return [PSCustomObject]@{
            AllowCleanup = $true
            OlderThan    = $null
            ModeLabel    = "Windows Update Download Cache"
            Reason       = "Windows Update verified up to date with no pending reboot"
        }
    }

    return [PSCustomObject]@{
        AllowCleanup = $true
        OlderThan    = $Cutoff24h
        ModeLabel    = "Windows Update Download Cache (>24h)"
        Reason       = "Windows Update did not run as Success in this session; applying 24h safety cutoff"
    }
}

function Parse-DismAnalyzeOutput {
    param ([string]$OutputText)

    $actualSize   = "Unknown"
    $backupsSize  = "Unknown"
    $reclaimable  = $null
    $recommended  = $null

    if (-not [string]::IsNullOrWhiteSpace($OutputText)) {
        if ($OutputText -match '(?im)Actual Size of Component Store\s*:\s*(.+)$') {
            $actualSize = $Matches[1].Trim()
        }
        if ($OutputText -match '(?im)Backups and Disabled Features\s*:\s*(.+)$') {
            $backupsSize = $Matches[1].Trim()
        }
        if ($OutputText -match '(?im)Number of Reclaimable Packages\s*:\s*(\d+)') {
            $reclaimable = [int]$Matches[1]
        }
        if ($OutputText -match '(?im)Component Store Cleanup Recommended\s*:\s*(Yes|No)') {
            $recommended = ($Matches[1] -ieq "Yes")
        }
    }

    return [PSCustomObject]@{
        ActualSize          = $actualSize
        BackupsSize         = $backupsSize
        ReclaimablePackages = $reclaimable
        CleanupRecommended  = $recommended
    }
}

function Get-WslVersionState {
    $wslExe = $null
    $cmd = Get-Command wsl.exe -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source -and (Test-Path -LiteralPath $cmd.Source)) {
        $wslExe = $cmd.Source
    } elseif (Test-Path -LiteralPath (Join-Path -Path $env:SystemRoot -ChildPath "System32\wsl.exe")) {
        $wslExe = Join-Path -Path $env:SystemRoot -ChildPath "System32\wsl.exe"
    }

    if (-not $wslExe) {
        return [PSCustomObject]@{
            Installed     = $false
            WslPath       = $null
            WslVersion    = $null
            KernelVersion = $null
            ExitCode      = -1
            RawOutput     = ""
        }
    }

    # Pre-check whether WSL is actually installed before spawning wsl.exe:
    # On systems without WSL, C:\Windows\System32\wsl.exe is an inbox stub that
    # can wait 60 seconds for a keypress when --version is called.
    $hasLxssReg = Test-Path -LiteralPath "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Lxss"
    $hasWslSvc  = $null -ne (Get-Service -Name "WSLService", "LxssManager" -ErrorAction SilentlyContinue)
    $hasWslPkg  = $false
    if ((-not $hasLxssReg) -and (-not $hasWslSvc)) {
        try {
            $pkg = Get-AppxPackage -Name "MicrosoftCorporationII.WindowsSubsystemForLinux" -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($pkg) { $hasWslPkg = $true }
        } catch {}
    }

    if ((-not $hasLxssReg) -and (-not $hasWslSvc) -and (-not $hasWslPkg)) {
        return [PSCustomObject]@{
            Installed     = $false
            WslPath       = $wslExe
            WslVersion    = $null
            KernelVersion = $null
            ExitCode      = 50
            RawOutput     = ""
        }
    }

    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $wslExe
        $psi.Arguments = "--version"
        $psi.UseShellExecute = $false
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
        $psi.EnvironmentVariables["WSL_UTF8"] = "1"

        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        $proc.Start() | Out-Null
        try { $proc.StandardInput.Close() } catch {}

        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        $proc.WaitForExit()

        $stdout = ($stdoutTask.GetAwaiter().GetResult() -replace "`0", "").Trim()
        $null   = $stderrTask.GetAwaiter().GetResult()
        $code   = [int]$proc.ExitCode
        $proc.Dispose()

        $wslVer = $null
        $kernVer = $null
        if ($stdout -match '(?im)WSL version\s*:\s*([^\r\n]+)')    { $wslVer = $Matches[1].Trim() }
        if ($stdout -match '(?im)Kernel version\s*:\s*([^\r\n]+)') { $kernVer = $Matches[1].Trim() }

        $isInstalled = ($code -eq 0) -and (-not [string]::IsNullOrWhiteSpace($wslVer))
        return [PSCustomObject]@{
            Installed     = $isInstalled
            WslPath       = $wslExe
            WslVersion    = $wslVer
            KernelVersion = $kernVer
            ExitCode      = $code
            RawOutput     = $stdout
        }
    } catch {
        return [PSCustomObject]@{
            Installed     = $false
            WslPath       = $wslExe
            WslVersion    = $null
            KernelVersion = $null
            ExitCode      = -1
            RawOutput     = ""
        }
    }
}

function Register-MicrosoftUpdateService {
    $muServiceId = "7971f918-a847-4430-9279-4a52d1efe18d"
    try {
        $sm = New-Object -ComObject Microsoft.Update.ServiceManager
        $existing = $null
        foreach ($svc in $sm.Services) {
            if ($svc.ServiceID -ieq $muServiceId) {
                $existing = $svc
                break
            }
        }
        if ($existing) {
            return [PSCustomObject]@{
                Available       = $true
                NewlyRegistered = $false
                ServiceId       = $muServiceId
                ErrorMessage    = ""
            }
        }

        # Flag 7 = asfAllowPendingRegistration(1) | asfAllowOnlineRegistration(2) | asfRegisterServiceWithAU(4)
        $sm.AddService2($muServiceId, 7, "") | Out-Null
        return [PSCustomObject]@{
            Available       = $true
            NewlyRegistered = $true
            ServiceId       = $muServiceId
            ErrorMessage    = ""
        }
    } catch {
        return [PSCustomObject]@{
            Available       = $false
            NewlyRegistered = $false
            ServiceId       = $muServiceId
            ErrorMessage    = $_.Exception.Message
        }
    }
}

# ---------------------------------------------------------------------------
# WINDETOX HELPER: DISM SOURCE RESOLVER & SYSTEM STATUS CHECKS
# ---------------------------------------------------------------------------
function Resolve-DismSourceTarget {
    param (
        [Parameter(Mandatory = $true)]
        [string]$RawInput
    )

    $trimmed = $RawInput.Trim().Trim('"').Trim("'")
    if ([string]::IsNullOrWhiteSpace($trimmed)) {
        return [PSCustomObject]@{ Kind = "Invalid"; Message = "Source path cannot be empty." }
    }

    # Already formatted as WIM:path:index or ESD:path:index
    if ($trimmed -match '^(?i)(WIM|ESD):.+:\d+$') {
        return [PSCustomObject]@{ Kind = "ReadySpec"; SourceSpec = $trimmed; FilePath = $null; ImageType = $Matches[1].ToUpper() }
    }

    # Normalize bare drive letter (e.g. "D" or "D:") to "D:\"
    if ($trimmed -match '^[A-Za-z]:?$') {
        $trimmed = $trimmed.Substring(0, 1) + ":\"
    }

    if (-not (Test-Path -LiteralPath $trimmed)) {
        return [PSCustomObject]@{ Kind = "Invalid"; Message = "Path not found: $trimmed" }
    }

    $item = Get-Item -LiteralPath $trimmed -ErrorAction SilentlyContinue
    if ($item -and -not $item.PSIsContainer) {
        $ext = $item.Extension.ToLowerInvariant()
        if ($ext -eq ".wim") {
            return [PSCustomObject]@{ Kind = "ImageFile"; ImageType = "WIM"; FilePath = $item.FullName; SourceSpec = $null }
        }
        if ($ext -eq ".esd") {
            return [PSCustomObject]@{ Kind = "ImageFile"; ImageType = "ESD"; FilePath = $item.FullName; SourceSpec = $null }
        }
        return [PSCustomObject]@{ Kind = "Invalid"; Message = "Unsupported file type '$ext'. Provide a .wim, .esd, mounted ISO drive, or Windows folder." }
    }

    # Folder or mounted ISO drive: check for sources\install.wim or sources\install.esd
    $wimCandidate = Join-Path -Path $trimmed -ChildPath "sources\install.wim"
    if (Test-Path -LiteralPath $wimCandidate) {
        return [PSCustomObject]@{ Kind = "ImageFile"; ImageType = "WIM"; FilePath = $wimCandidate; SourceSpec = $null }
    }
    $esdCandidate = Join-Path -Path $trimmed -ChildPath "sources\install.esd"
    if (Test-Path -LiteralPath $esdCandidate) {
        return [PSCustomObject]@{ Kind = "ImageFile"; ImageType = "ESD"; FilePath = $esdCandidate; SourceSpec = $null }
    }

    # Direct folder (e.g. X:\Windows or X:\Windows\WinSxS)
    return [PSCustomObject]@{ Kind = "ReadySpec"; SourceSpec = $trimmed.TrimEnd('\'); FilePath = $null; ImageType = "Folder" }
}

function Parse-DismCheckHealthOutput {
    param ([string]$OutputText)

    if ([string]::IsNullOrWhiteSpace($OutputText)) {
        return "Unknown"
    }
    if ($OutputText -match 'No component store corruption detected') {
        return "Healthy"
    }
    if ($OutputText -match 'component store is not repairable|cannot be repaired|unrepairable') {
        return "NonRepairable"
    }
    if ($OutputText -match 'component store is repairable') {
        return "Repairable"
    }
    return "Unknown"
}

function Get-DismHealthState {
    # Uses native dism.exe /CheckHealth /English instead of the Dism PowerShell module
    # so it works reliably on both x64 and ARM64 in PowerShell 5.1 and PowerShell 7.
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "dism.exe"
    $psi.Arguments = "/Online /Cleanup-Image /CheckHealth /English"
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $proc.Start() | Out-Null

    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
    $stderrTask = $proc.StandardError.ReadToEndAsync()
    $proc.WaitForExit()

    $stdout = $stdoutTask.GetAwaiter().GetResult()
    $stderr = $stderrTask.GetAwaiter().GetResult()
    $exitCode = [int]$proc.ExitCode
    $proc.Dispose()

    $state = Parse-DismCheckHealthOutput -OutputText $stdout
    return [PSCustomObject]@{
        State     = $state
        ExitCode  = $exitCode
        RawOutput = $stdout.Trim()
        StdErr    = $stderr.Trim()
    }
}

function Parse-DismWimInfoOutput {
    param ([string]$OutputText)

    $images = @()
    if ([string]::IsNullOrWhiteSpace($OutputText)) { return $images }

    $current = $null
    foreach ($rawLine in ($OutputText -split "`r?`n")) {
        $line = $rawLine.Trim()
        if ($line -match '^Index\s*:\s*(\d+)$') {
            if ($current) { $images += $current }
            $current = [PSCustomObject]@{
                ImageIndex = [int]$Matches[1]
                ImageName  = ""
                ImageSize  = ""
            }
        } elseif ($current -and $line -match '^Name\s*:\s*(.+)$') {
            $current.ImageName = $Matches[1].Trim()
        } elseif ($current -and $line -match '^Size\s*:\s*(.+)$') {
            $current.ImageSize = $Matches[1].Trim()
        }
    }
    if ($current) { $images += $current }
    return $images
}

function Get-DismWimImages {
    param (
        [Parameter(Mandatory = $true)]
        [string]$ImagePath
    )

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "dism.exe"
    $psi.Arguments = "/Get-WimInfo /WimFile:`"$ImagePath`" /English"
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $proc.Start() | Out-Null

    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
    $stderrTask = $proc.StandardError.ReadToEndAsync()
    $proc.WaitForExit()

    $stdout = $stdoutTask.GetAwaiter().GetResult()
    $stderr = $stderrTask.GetAwaiter().GetResult()
    $exitCode = [int]$proc.ExitCode
    $proc.Dispose()

    if ($exitCode -ne 0) {
        throw "dism.exe /Get-WimInfo failed with exit code $exitCode ($($stderr.Trim()))."
    }

    return @(Parse-DismWimInfoOutput -OutputText $stdout)
}

function Get-WindowsUpdateBlockReason {
    $wuauserv = Get-Service -Name wuauserv -ErrorAction SilentlyContinue
    if ($wuauserv -and $wuauserv.StartType -eq "Disabled") {
        return "Windows Update service (wuauserv) is disabled."
    }

    $policyPath = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate"
    $disableAccess = (Get-ItemProperty -Path $policyPath -Name "DisableWindowsUpdateAccess" -ErrorAction SilentlyContinue).DisableWindowsUpdateAccess
    $userPolicyPath = "HKCU:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate"
    $userDisableAccess = (Get-ItemProperty -Path $userPolicyPath -Name "DisableWindowsUpdateAccess" -ErrorAction SilentlyContinue).DisableWindowsUpdateAccess
    if ($disableAccess -eq 1 -or $userDisableAccess -eq 1) {
        return "Windows Updates are restricted by Group Policy (DisableWindowsUpdateAccess)."
    }

    $uxSettingsPath = "HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings"
    $pauseKeys = @("PauseUpdatesExpiryTime", "PauseQualityUpdatesEndTime", "PauseFeatureUpdatesEndTime")
    $pausedUntil = $null
    foreach ($k in $pauseKeys) {
        $expiry = (Get-ItemProperty -Path $uxSettingsPath -Name $k -ErrorAction SilentlyContinue).$k
        if ($expiry) {
            try {
                $dt = [datetime]$expiry
                if ($dt -gt (Get-Date)) {
                    if ($null -eq $pausedUntil -or $dt -gt $pausedUntil) { $pausedUntil = $dt }
                }
            } catch {}
        }
    }
    if ($pausedUntil) {
        return "Windows Updates are paused until $($pausedUntil.ToString('yyyy-MM-dd HH:mm'))."
    }

    return $null
}

function Get-PendingRebootStatus {
    $reasons = @($Global:RebootReasons)
    if (Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending") {
        $reasons += "Windows Component Based Servicing (CBS) has a pending reboot"
    }
    if (Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired") {
        $reasons += "Windows Update has a pending reboot"
    }
    try {
        $wuSysInfo = New-Object -ComObject Microsoft.Update.SystemInfo
        if ($wuSysInfo.RebootRequired) {
            $reasons += "Windows Update SystemInfo reports a reboot is required"
        }
    } catch {}
    $uniqueReasons = @($reasons | Select-Object -Unique)
    return [PSCustomObject]@{
        Needed  = ($uniqueReasons.Count -gt 0)
        Reasons = $uniqueReasons
    }
}

# ---------------------------------------------------------------------------
# WINDETOX HELPERS: SFC CBS.LOG PARSER, SERVICING REBOOT CHECK, & QUICKEDIT GUARD
# ---------------------------------------------------------------------------
function Initialize-ConsoleNativeHelper {
    if (-not ("ConsoleQuickEditHelper" -as [type])) {
        $cs = @'
using System;
using System.Runtime.InteropServices;
public static class ConsoleQuickEditHelper {
    private const int STD_INPUT_HANDLE = -10;
    private const uint ENABLE_QUICK_EDIT_MODE = 0x0040;
    private const uint ENABLE_EXTENDED_FLAGS = 0x0080;
    private const uint ES_CONTINUOUS = 0x80000000;
    private const uint ES_SYSTEM_REQUIRED = 0x00000001;

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GetStdHandle(int nStdHandle);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint SetThreadExecutionState(uint esFlags);

    public static bool TryDisableQuickEdit(out uint originalMode) {
        originalMode = 0;
        IntPtr handle = GetStdHandle(STD_INPUT_HANDLE);
        if (handle == IntPtr.Zero || handle == new IntPtr(-1)) return false;
        if (!GetConsoleMode(handle, out originalMode)) return false;
        uint newMode = (originalMode & ~ENABLE_QUICK_EDIT_MODE) | ENABLE_EXTENDED_FLAGS;
        return SetConsoleMode(handle, newMode);
    }

    public static bool TryRestoreMode(uint originalMode) {
        IntPtr handle = GetStdHandle(STD_INPUT_HANDLE);
        if (handle == IntPtr.Zero || handle == new IntPtr(-1)) return false;
        return SetConsoleMode(handle, originalMode);
    }

    public static bool TryPreventSleep() {
        return SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED) != 0;
    }

    public static bool TryAllowSleep() {
        return SetThreadExecutionState(ES_CONTINUOUS) != 0;
    }
}
'@
        Add-Type -TypeDefinition $cs -ErrorAction Stop
    }
}

function Disable-ConsoleQuickEdit {
    try {
        Initialize-ConsoleNativeHelper
        [uint32]$origMode = 0
        $ok = [ConsoleQuickEditHelper]::TryDisableQuickEdit([ref]$origMode)
        return [PSCustomObject]@{ Changed = $ok; OriginalMode = $origMode }
    } catch {
        return [PSCustomObject]@{ Changed = $false; OriginalMode = [uint32]0 }
    }
}

function Restore-ConsoleQuickEdit {
    param ([object]$State)
    if ($State -and $State.Changed) {
        try {
            [ConsoleQuickEditHelper]::TryRestoreMode([uint32]$State.OriginalMode) | Out-Null
        } catch {}
    }
}

function Enable-UnattendedWakeLock {
    try {
        Initialize-ConsoleNativeHelper
        return [bool]([ConsoleQuickEditHelper]::TryPreventSleep())
    } catch {
        return $false
    }
}

function Disable-UnattendedWakeLock {
    try {
        if ("ConsoleQuickEditHelper" -as [type]) {
            [ConsoleQuickEditHelper]::TryAllowSleep() | Out-Null
        }
    } catch {}
}

function Test-IsServicingRebootPending {
    $reasons = @()
    if (Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending") {
        $reasons += "CBS RebootPending"
    }
    if (Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired") {
        $reasons += "Windows Update RebootRequired"
    }
    foreach ($r in @($Global:RebootReasons)) {
        if ($r -match 'Windows Update requires a reboot') {
            $reasons += "Windows Update installed in current run requires reboot"
            break
        }
    }
    $unique = @($reasons | Select-Object -Unique)
    return [PSCustomObject]@{
        Pending = ($unique.Count -gt 0)
        Summary = ($unique -join ", ")
    }
}

function Invoke-DefenderSignatureUpdateWithTimeout {
    param (
        [int]$TimeoutSeconds = 90
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)

    $RunProcessWithDeadline = {
        param([string]$FilePath, [string]$Arguments, [string]$Label)

        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $FilePath
        $psi.Arguments = $Arguments
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true

        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        $proc.Start() | Out-Null

        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $nextHeartbeatSec = 15
        $timedOut = $false

        try {
            while (-not $proc.WaitForExit(1000)) {
                if ((Get-Date) -ge $deadline) {
                    $timedOut = $true
                    try { $proc.Kill() } catch {}
                    break
                }
                if ($sw.Elapsed.TotalSeconds -ge $nextHeartbeatSec) {
                    Write-Host (" -> Still updating Microsoft Defender definitions ({0}s elapsed)..." -f [int]$sw.Elapsed.TotalSeconds) -ForegroundColor Gray
                    $nextHeartbeatSec += 15
                }
            }

            if ($timedOut) {
                return [PSCustomObject]@{
                    TimedOut = $true
                    ExitCode = -1
                    Method   = $Label
                    StdOut   = ""
                    StdErr   = ""
                }
            }

            $outText = $stdoutTask.GetAwaiter().GetResult()
            $errText = $stderrTask.GetAwaiter().GetResult()
            return [PSCustomObject]@{
                TimedOut = $false
                ExitCode = [int]$proc.ExitCode
                Method   = $Label
                StdOut   = if ($outText) { $outText.Trim() } else { "" }
                StdErr   = if ($errText) { $errText.Trim() } else { "" }
            }
        } finally {
            $sw.Stop()
            $proc.Dispose()
        }
    }

    # Locate newest valid MpCmdRun.exe (ignoring non-version folders like CurrentVersion unless MpCmdRun.exe exists inside)
    $mpCmdCandidates = @()
    $platformDir = Join-Path -Path $env:ProgramData -ChildPath "Microsoft\Windows Defender\Platform"
    if (Test-Path -LiteralPath $platformDir) {
        $validPlats = @(Get-ChildItem -LiteralPath $platformDir -Directory -ErrorAction SilentlyContinue |
            Where-Object { Test-Path -LiteralPath (Join-Path -Path $_.FullName -ChildPath "MpCmdRun.exe") } |
            Sort-Object LastWriteTime -Descending)
        foreach ($plat in $validPlats) {
            $mpCmdCandidates += (Join-Path -Path $plat.FullName -ChildPath "MpCmdRun.exe")
        }
    }
    $inboxMpCmd = Join-Path -Path $env:ProgramFiles -ChildPath "Windows Defender\MpCmdRun.exe"
    if (Test-Path -LiteralPath $inboxMpCmd) {
        $mpCmdCandidates += $inboxMpCmd
    }
    $mpCmdExe = $mpCmdCandidates | Select-Object -First 1

    # Primary isolated child process: MpCmdRun.exe -SignatureUpdate
    $firstResult = $null
    if ($mpCmdExe) {
        $firstResult = & $RunProcessWithDeadline -FilePath $mpCmdExe -Arguments "-SignatureUpdate" -Label "MpCmdRun.exe"
        if ($firstResult.TimedOut -or $firstResult.ExitCode -eq 0) {
            return $firstResult
        }
        Write-Log "MpCmdRun.exe -SignatureUpdate exited with code $($firstResult.ExitCode); trying Update-MpSignature fallback within remaining timeout..." "WARNING"
    }

    # Secondary isolated child process within remaining deadline: powershell.exe Update-MpSignature
    if ((Get-Date) -ge $deadline) {
        return [PSCustomObject]@{
            TimedOut = $true
            ExitCode = -1
            Method   = "MpCmdRun.exe"
            StdOut   = ""
            StdErr   = ""
        }
    }

    $ps51Exe = Join-Path -Path $env:SystemRoot -ChildPath "System32\WindowsPowerShell\v1.0\powershell.exe"
    $shellExe = if (Test-Path -LiteralPath $ps51Exe) { $ps51Exe } else { "powershell.exe" }
    return (& $RunProcessWithDeadline -FilePath $shellExe -Arguments "-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command `"Update-MpSignature -ErrorAction Stop`"" -Label "Update-MpSignature")
}

function Write-SystemLogHeader {
    $cvPath = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion"
    $cv = Get-ItemProperty -Path $cvPath -ErrorAction SilentlyContinue
    $displayVer = if ($cv.DisplayVersion) { $cv.DisplayVersion } else { "Unknown" }
    $buildStr = if ($cv.CurrentBuild) {
        if ($null -ne $cv.UBR) { "$($cv.CurrentBuild).$($cv.UBR)" } else { "$($cv.CurrentBuild)" }
    } else { "Unknown" }
    $psVer = "$($PSVersionTable.PSEdition) $($PSVersionTable.PSVersion)"
    $user = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    $sysFreeBytes = Get-SystemDriveFreeBytes
    $sysFreeText = if ($null -ne $sysFreeBytes) { Format-ByteSize -Bytes $sysFreeBytes } else { "Unavailable" }

    Write-Log ("System: {0} | OS: Windows 11 {1} (Build {2}) | Arch: {3} | PS: {4} | User: {5} | SysDriveFree: {6}" -f `
        $env:COMPUTERNAME, $displayVer, $buildStr, $env:PROCESSOR_ARCHITECTURE, $psVer, $user, $sysFreeText) "INFO"
}

function Parse-SfcCbsLines {
    param (
        [string[]]$SrLines,
        [int]$ExitCode
    )

    $unrepairable = 0
    $repairedFiles = 0
    $repairedComponents = 0
    $sawRepairZero = $false
    $sawVerifyComplete = $false
    $sawRepairComplete = $false

    foreach ($line in @($SrLines)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line -match 'Cannot repair member file|unable to fix') {
            $unrepairable++
        } elseif ($line -match 'Repaired file|successfully repaired') {
            $repairedFiles++
        } elseif ($line -match 'Repairing\s+(\d+)\s+components') {
            $cnt = [int]$Matches[1]
            if ($cnt -eq 0) {
                $sawRepairZero = $true
            } elseif ($cnt -gt $repairedComponents) {
                $repairedComponents = $cnt
            }
        } elseif ($line -match 'Verify complete') {
            $sawVerifyComplete = $true
        } elseif ($line -match 'Repair complete') {
            $sawRepairComplete = $true
        }
    }

    $repaired = [Math]::Max($repairedFiles, $repairedComponents)

    if ($unrepairable -gt 0) {
        return [PSCustomObject]@{
            Outcome           = "Unrepairable"
            RepairedCount     = $repaired
            UnrepairableCount = $unrepairable
            Summary           = "Found $unrepairable corrupt file(s) that could not be repaired ($repaired repaired). Check C:\Windows\Logs\CBS\CBS.log."
        }
    }
    if ($repaired -gt 0) {
        return [PSCustomObject]@{
            Outcome           = "Repaired"
            RepairedCount     = $repaired
            UnrepairableCount = 0
            Summary           = "Corrupt system files found and repaired ($repaired component(s)/file(s), verified via CBS.log)."
        }
    }
    if ($ExitCode -ne 0 -and (-not $sawRepairZero) -and (-not $sawRepairComplete)) {
        return [PSCustomObject]@{
            Outcome           = "Failed"
            RepairedCount     = 0
            UnrepairableCount = 0
            Summary           = "SFC exited with code $ExitCode and did not complete verification in CBS.log."
        }
    }
    if ($sawRepairZero -or $sawRepairComplete -or $sawVerifyComplete) {
        return [PSCustomObject]@{
            Outcome           = "Clean"
            RepairedCount     = 0
            UnrepairableCount = 0
            Summary           = "No integrity violations found (verified via CBS.log)."
        }
    }
    return [PSCustomObject]@{
        Outcome           = "Unknown"
        RepairedCount     = 0
        UnrepairableCount = 0
        Summary           = "SFC exited with code $ExitCode, but no [SR] summary lines were found in CBS.log."
    }
}

function Get-SfcCbsOutcome {
    param (
        [Parameter(Mandatory = $true)]
        [datetime]$StartTime,
        [int]$ExitCode = 0
    )

    $cbsPath = Join-Path -Path $env:SystemRoot -ChildPath "Logs\CBS\CBS.log"
    $srLines = @()
    $cutoff = $StartTime.AddSeconds(-2)

    if (Test-Path -LiteralPath $cbsPath) {
        try {
            # Open with FileShare.ReadWrite so TrustedInstaller locks never block reading
            $fs = New-Object System.IO.FileStream($cbsPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            try {
                # Only scan the tail of CBS.log (last 4 MB max) for speed
                $maxTail = [long](4 * 1024 * 1024)
                if ($fs.Length -gt $maxTail) {
                    $fs.Seek(-$maxTail, [System.IO.SeekOrigin]::End) | Out-Null
                }
                $sr = New-Object System.IO.StreamReader($fs)
                while ($null -ne ($ln = $sr.ReadLine())) {
                    if ($ln -match '\[SR\]' -and $ln -match '^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})') {
                        try {
                            $ts = [datetime]::ParseExact($Matches[1], "yyyy-MM-dd HH:mm:ss", [System.Globalization.CultureInfo]::InvariantCulture)
                            if ($ts -ge $cutoff) {
                                $srLines += $ln
                            }
                        } catch {}
                    }
                }
            } finally {
                $fs.Dispose()
            }
        } catch {
            Write-Log "Warning: Could not read CBS.log for SFC analysis: $($_.Exception.Message)" "WARNING"
        }
    }

    return Parse-SfcCbsLines -SrLines $srLines -ExitCode $ExitCode
}

function Read-CbsSfcProgressChunk {
    param (
        [Parameter(Mandatory = $true)]
        [string]$CbsPath,
        [Parameter(Mandatory = $true)]
        [ref]$Offset
    )

    $addedComponents = 0
    $sawRepairPhase = $false

    if (-not (Test-Path -LiteralPath $CbsPath)) {
        return [PSCustomObject]@{
            VerifiedAdded  = 0
            SawRepairPhase = $false
        }
    }

    try {
        $fs = New-Object System.IO.FileStream($CbsPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $len = [long]$fs.Length
            if ($len -lt [long]$Offset.Value) {
                # CBS.log rotated mid-scan; restart from beginning of new file
                $Offset.Value = [long]0
            }
            $avail = $len - [long]$Offset.Value
            if ($avail -gt 0) {
                $toRead = [int][Math]::Min($avail, [long]1048576)
                $null = $fs.Seek([long]$Offset.Value, [System.IO.SeekOrigin]::Begin)
                $buf = New-Object byte[] $toRead
                $readBytes = $fs.Read($buf, 0, $toRead)
                if ($readBytes -gt 0) {
                    $lastNl = [Array]::LastIndexOf($buf, [byte]10, ($readBytes - 1), $readBytes)
                    if ($lastNl -ge 0) {
                        $chunkText = [System.Text.Encoding]::UTF8.GetString($buf, 0, ($lastNl + 1))
                        $Offset.Value = [long]$Offset.Value + [long]($lastNl + 1)
                        foreach ($ln in ($chunkText -split "\r?\n")) {
                            if ($ln -match '\[SR\]') {
                                if ($ln -match '\[SR\]\s+Verifying\s+(\d+)\s+components') {
                                    $addedComponents += [int]$Matches[1]
                                } elseif ($ln -match '\[SR\]\s+Repairing\s+(\d+)\s+components') {
                                    $sawRepairPhase = $true
                                }
                            }
                        }
                    }
                }
            }
        } finally {
            $fs.Dispose()
        }
    } catch {}

    return [PSCustomObject]@{
        VerifiedAdded  = $addedComponents
        SawRepairPhase = $sawRepairPhase
    }
}

function Get-SfcSpeedAssessment {
    param (
        [double]$ElapsedSeconds,
        [int]$VerifiedComponents,
        [int]$ExpectedTotalComponents = 22000,
        [double]$MinMeasureSeconds = 45,
        [double]$SlowTotalThresholdSeconds = 300,
        [double]$MinRemainingToWarnSeconds = 180
    )

    if ($ElapsedSeconds -lt $MinMeasureSeconds) {
        return [PSCustomObject]@{
            IsSlow           = $false
            Reason           = "WarmingUp"
            PercentApprox    = 0
            EstMinutesLeft   = 0
            ComponentsPerSec = 0.0
        }
    }

    if ($VerifiedComponents -le 0) {
        return [PSCustomObject]@{
            IsSlow           = $true
            Reason           = "StalledOrLessThanOneBatch"
            PercentApprox    = 0
            EstMinutesLeft   = 15
            ComponentsPerSec = 0.0
        }
    }

    $rate = [double]$VerifiedComponents / $ElapsedSeconds
    $remainingComps = [Math]::Max(0, ($ExpectedTotalComponents - $VerifiedComponents))
    $estRemainingSec = if ($rate -gt 0) { $remainingComps / $rate } else { 9999.0 }
    $estTotalSec = $ElapsedSeconds + $estRemainingSec
    $pct = [Math]::Min(99, [Math]::Max(1, [int][Math]::Round(([double]$VerifiedComponents / [double]$ExpectedTotalComponents) * 100.0)))
    $estMinLeft = [Math]::Max(3, [int][Math]::Round($estRemainingSec / 60.0))

    $isSlow = ($estTotalSec -gt $SlowTotalThresholdSeconds) -and ($estRemainingSec -ge $MinRemainingToWarnSeconds)

    return [PSCustomObject]@{
        IsSlow           = $isSlow
        Reason           = if ($isSlow) { "SlowRate" } else { "NormalRate" }
        PercentApprox    = $pct
        EstMinutesLeft   = $estMinLeft
        ComponentsPerSec = [Math]::Round($rate, 1)
    }
}

function Invoke-SfcWithCbsAnalysis {
    param ([string]$Label = "SFC /scannow")

    $srvReboot = Test-IsServicingRebootPending
    if ($srvReboot.Pending) {
        $Global:RebootReasons += "Pending Windows servicing reboot must complete before SFC /scannow can run"
        $deferMsg = "Deferred $Label because a Windows servicing reboot is pending ($($srvReboot.Summary)). Reboot first, then re-run."
        Write-Log "SFC: $deferMsg" "WARNING"
        Write-Host " -> Deferred: A Windows servicing reboot is pending. Reboot first, then re-run SFC." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Warning"
        return
    }

    $cbsPath = Join-Path -Path $env:SystemRoot -ChildPath "Logs\CBS\CBS.log"
    [long]$cbsOffset = 0
    if (Test-Path -LiteralPath $cbsPath) {
        try { $cbsOffset = [long](Get-Item -LiteralPath $cbsPath -ErrorAction Stop).Length } catch { $cbsOffset = 0 }
    }

    $sfcStart = Get-Date
    Write-Log "Running $Label..." "INFO"
    Write-Host "Running $Label..." -ForegroundColor Cyan
    Write-Host " -> Tip: Press [S] during verification to skip SFC now & reboot (SFC runs much faster after a fresh reboot. Note that 1-2% per second is as fast as it gets)." -ForegroundColor Gray

    Clear-ConsoleInputBuffer
    $sfcProc = Start-Process -FilePath "sfc.exe" -ArgumentList "/scannow" -PassThru -NoNewWindow

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $verifiedComponents = 0
    $repairPhaseStarted = $false
    $slowWarningShown = $false
    $userSkippedSfc = $false
    $nextCbsPollSec = 3.0

    try {
        while (-not $sfcProc.WaitForExit(500)) {
            # Poll CBS.log every ~3 seconds for real-time [SR] component speed & repair-phase state
            if ($sw.Elapsed.TotalSeconds -ge $nextCbsPollSec) {
                $chunk = Read-CbsSfcProgressChunk -CbsPath $cbsPath -Offset ([ref]$cbsOffset)
                $verifiedComponents += $chunk.VerifiedAdded
                if ($chunk.SawRepairPhase) {
                    $repairPhaseStarted = $true
                }
                $nextCbsPollSec = $sw.Elapsed.TotalSeconds + 3.0

                if ((-not $slowWarningShown) -and (-not $repairPhaseStarted)) {
                    $speed = Get-SfcSpeedAssessment -ElapsedSeconds $sw.Elapsed.TotalSeconds -VerifiedComponents $verifiedComponents
                    if ($speed.IsSlow) {
                        $slowWarningShown = $true
                        if ($speed.Reason -eq "StalledOrLessThanOneBatch") {
                            Write-Host ("`n -> Notice: $Label is moving very slowly (<1% verified after {0}s; Windows servicing is likely busy)." -f [int]$sw.Elapsed.TotalSeconds) -ForegroundColor Yellow
                        } else {
                            Write-Host ("`n -> Notice: $Label is progressing slowly (~{0}% verified at {1} components/s; est. ~{2} min remaining)." -f $speed.PercentApprox, $speed.ComponentsPerSec, $speed.EstMinutesLeft) -ForegroundColor Yellow
                        }
                        Write-Host " -> SFC runs much faster right after a fresh reboot. Press [S] at any time to skip SFC now & proceed to summary/reboot, or do nothing to let it finish." -ForegroundColor Yellow
                        Write-Log ("SFC speed monitor: slow scan detected after {0}s ({1} components verified, reason={2}, estMinLeft=~{3}). Non-blocking [S] skip offered." -f [int]$sw.Elapsed.TotalSeconds, $verifiedComponents, $speed.Reason, $speed.EstMinutesLeft) "INFO"
                    }
                }
            }

            # Non-blocking [S] skip hotkey (active only during read-only verification phase, never once repair begins)
            if (-not $repairPhaseStarted) {
                try {
                    while ([Console]::KeyAvailable) {
                        $k = [Console]::ReadKey($true)
                        if ($k.Key -eq [ConsoleKey]::S) {
                            $userSkippedSfc = $true
                            break
                        }
                    }
                } catch {}
            }

            if ($userSkippedSfc) {
                try {
                    if (-not $sfcProc.HasExited) {
                        $sfcProc.Kill()
                        $null = $sfcProc.WaitForExit(5000)
                    }
                } catch {}
                break
            }
        }
    } finally {
        $sw.Stop()
    }

    if ($userSkippedSfc) {
        $elapsedSec = [int]$sw.Elapsed.TotalSeconds
        $Global:RebootReasons += "SFC /scannow was skipped due to slow progress (reboot recommended before re-running SFC)"
        $skipMsg = "Skipped $Label at user request ([S]) after ${elapsedSec}s (~$verifiedComponents components verified). Reboot first, then re-run SFC."
        Write-Log "SFC: $skipMsg" "WARNING"
        Write-Host "`n -> Skipped $Label ([S] pressed after ${elapsedSec}s)." -ForegroundColor Yellow
        Write-Host " -> Fast re-run after reboot: launch WinDetox -> press [N] (uncheck all) -> Space on 'System File Checker' -> Enter." -ForegroundColor Cyan
        $Global:CurrentTaskStatus = "Skipped"
        return
    }

    $sfcExit = [int]$sfcProc.ExitCode
    Write-Log "$Label exited with code $sfcExit. Analyzing CBS.log [SR] entries..." "INFO"

    $outcome = Get-SfcCbsOutcome -StartTime $sfcStart -ExitCode $sfcExit

    # Secondary check in case CBS RebootPending became active mid-scan
    if ((Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending") -and $outcome.Outcome -in @("Failed", "Unknown")) {
        $Global:RebootReasons += "Pending Windows servicing reboot must complete before SFC /scannow can run"
        $deferMsg = "SFC could not complete because a Windows servicing reboot is pending. Restart Windows and run SFC again."
        Write-Log "SFC: $deferMsg" "WARNING"
        Write-Host " -> Deferred: $deferMsg" -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Warning"
        return
    }

    switch ($outcome.Outcome) {
        "Clean" {
            Write-Log "SFC: $($outcome.Summary)" "SUCCESS"
            Write-Host " -> SFC: $($outcome.Summary)" -ForegroundColor Green
        }
        "Repaired" {
            $Global:RebootReasons += "System File Checker repaired corrupt system files"
            Write-Log "SFC: $($outcome.Summary)" "SUCCESS"
            Write-Host " -> SFC: $($outcome.Summary)" -ForegroundColor Green
        }
        "Unrepairable" {
            Write-Log "SFC: $($outcome.Summary)" "WARNING"
            Write-Host " -> Warning: SFC $($outcome.Summary)" -ForegroundColor Yellow
            $Global:CurrentTaskStatus = "Warning"
        }
        "Failed" {
            throw "SFC failed: $($outcome.Summary)"
        }
        default {
            Write-Log "SFC: $($outcome.Summary)" "WARNING"
            Write-Host " -> Warning: $($outcome.Summary)" -ForegroundColor Yellow
            $Global:CurrentTaskStatus = "Warning"
        }
    }
}

# ---------------------------------------------------------------------------
# WINDETOX HELPER: PREREQUISITE BOOTSTRAP (SAFE ELEVATION, WINGET & POWERSHELL 7)
# ---------------------------------------------------------------------------
function Enable-Tls12 {
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    } catch {}
}

function Get-WindowsInstallArch {
    try {
        $osArch = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString().ToLowerInvariant()
        if ($osArch -eq "arm64") { return "arm64" }
        if ($osArch -eq "x64")   { return "x64" }
        if ($osArch -eq "x86")   { return "x86" }
    } catch {}

    try {
        $cpu = Get-CimInstance -ClassName Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cpu) {
            switch ([int]$cpu.Architecture) {
                12 { return "arm64" }
                9  { return "x64" }
                0  { return "x86" }
            }
        }
    } catch {}

    $envArch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    switch -Regex ($envArch) {
        'ARM64' { return "arm64" }
        '64'    { return "x64" }
        default { return "x86" }
    }
}

function Resolve-PwshExecutable {
    $cmd = Get-Command pwsh.exe -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source -and (Test-Path -LiteralPath $cmd.Source)) {
        return $cmd.Source
    }

    $candidates = @(
        (Join-Path -Path $env:ProgramFiles -ChildPath "PowerShell\7\pwsh.exe"),
        (Join-Path -Path $env:ProgramFiles -ChildPath "PowerShell\7-preview\pwsh.exe"),
        (Join-Path -Path $env:LOCALAPPDATA -ChildPath "Microsoft\WindowsApps\pwsh.exe")
    )
    foreach ($p in $candidates) {
        if ($p -and (Test-Path -LiteralPath $p)) {
            return $p
        }
    }

    try {
        $appPath = (Get-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\pwsh.exe" -ErrorAction SilentlyContinue).'(default)'
        if ($appPath -and (Test-Path -LiteralPath $appPath)) {
            return $appPath
        }
    } catch {}

    return $null
}

function Resolve-WingetExecutable {
    $cmd = Get-Command winget.exe -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source -and (Test-Path -LiteralPath $cmd.Source)) {
        return $cmd.Source
    }

    $aliasPath = Join-Path -Path $env:LOCALAPPDATA -ChildPath "Microsoft\WindowsApps\winget.exe"
    if (Test-Path -LiteralPath $aliasPath) {
        return $aliasPath
    }

    try {
        $pkg = Get-AppxPackage -Name "Microsoft.DesktopAppInstaller" -ErrorAction SilentlyContinue |
            Sort-Object Version -Descending | Select-Object -First 1
        if ($pkg -and $pkg.InstallLocation) {
            $pkgExe = Join-Path -Path $pkg.InstallLocation -ChildPath "winget.exe"
            if (Test-Path -LiteralPath $pkgExe) {
                return $pkgExe
            }
        }
    } catch {}

    return $null
}

function Invoke-FileDownload {
    param (
        [Parameter(Mandatory = $true)]
        [string]$Uri,
        [Parameter(Mandatory = $true)]
        [string]$OutFile,
        [hashtable]$Headers = @{ "User-Agent" = "WinDetox-Script" },
        [int]$TimeoutSec = 180
    )

    Enable-Tls12
    $prevProgress = $ProgressPreference
    $ProgressPreference = "SilentlyContinue"
    try {
        Invoke-WebRequest -Uri $Uri -OutFile $OutFile -Headers $Headers -TimeoutSec $TimeoutSec -UseBasicParsing -ErrorAction Stop
    } finally {
        $ProgressPreference = $prevProgress
    }
}

function Install-WingetBootstrap {
    param (
        [switch]$DryRun
    )

    $arch = Get-WindowsInstallArch
    if ($DryRun) {
        Write-Host " -> [SIMULATION] Would download official Winget release (microsoft/winget-cli) + $arch dependencies and install via Add-AppxPackage." -ForegroundColor Yellow
        Write-Log "[SIMULATION] Winget bootstrap install simulated for arch: $arch." "INFO"
        return [PSCustomObject]@{
            Success      = $true
            WingetPath   = (Resolve-WingetExecutable)
            ErrorMessage = ""
        }
    }

    $tempDir = Join-Path -Path $env:TEMP -ChildPath ("WinDetox_Bootstrap_Winget_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null

    try {
        Enable-Tls12
        $headers = @{ "User-Agent" = "WinDetox-Script" }
        Write-Host " -> Fetching latest official Winget release info from GitHub..." -ForegroundColor Cyan
        Write-Log "Fetching latest Winget release metadata from GitHub (arch: $arch)..." "INFO"

        $releaseTag   = "latest"
        $bundleName   = $null
        $bundleUrl    = $null
        $bundleSizeMb = $null
        $depZipName   = $null
        $depZipUrl    = $null
        $depZipSizeMb = $null

        try {
            $release = Invoke-RestMethod -Uri "https://api.github.com/repos/microsoft/winget-cli/releases/latest" -Headers $headers -TimeoutSec 30 -ErrorAction Stop
            $bundleAsset = $release.assets | Where-Object { $_.name -match '^Microsoft\.DesktopAppInstaller_.*\.msixbundle$' } | Select-Object -First 1
            if (-not $bundleAsset) {
                throw "Could not find Microsoft.DesktopAppInstaller .msixbundle asset in GitHub release $($release.tag_name)."
            }
            $releaseTag   = [string]$release.tag_name
            $bundleName   = [string]$bundleAsset.name
            $bundleUrl    = [string]$bundleAsset.browser_download_url
            $bundleSizeMb = $bundleAsset.size / 1MB

            $depZipAsset = $release.assets | Where-Object { $_.name -eq "DesktopAppInstaller_Dependencies.zip" } | Select-Object -First 1
            if ($depZipAsset) {
                $depZipName   = [string]$depZipAsset.name
                $depZipUrl    = [string]$depZipAsset.browser_download_url
                $depZipSizeMb = $depZipAsset.size / 1MB
            }
        } catch {
            Write-Log "GitHub API metadata lookup failed ($($_.Exception.Message)); falling back to direct latest release asset URLs." "WARNING"
            Write-Host " -> GitHub API metadata unavailable (possible rate limit); falling back to direct release URLs..." -ForegroundColor Yellow
            $releaseTag = "latest"
            $bundleName = "Microsoft.DesktopAppInstaller_8wekyb3d8bbwe.msixbundle"
            $bundleUrl  = "https://github.com/microsoft/winget-cli/releases/latest/download/$bundleName"
            $depZipName = "DesktopAppInstaller_Dependencies.zip"
            $depZipUrl  = "https://github.com/microsoft/winget-cli/releases/latest/download/$depZipName"
        }

        $bundlePath = Join-Path -Path $tempDir -ChildPath $bundleName
        if ($null -ne $bundleSizeMb) {
            Write-Host (" -> Downloading {0} ({1:N1} MB)..." -f $bundleName, $bundleSizeMb) -ForegroundColor Cyan
        } else {
            Write-Host " -> Downloading $bundleName..." -ForegroundColor Cyan
        }
        Invoke-FileDownload -Uri $bundleUrl -OutFile $bundlePath -Headers $headers -TimeoutSec 180

        $depFiles = @()
        if ($depZipUrl) {
            $depZipPath = Join-Path -Path $tempDir -ChildPath $depZipName
            $depExtractDir = Join-Path -Path $tempDir -ChildPath "deps"
            if ($null -ne $depZipSizeMb) {
                Write-Host (" -> Downloading {0} ({1:N1} MB)..." -f $depZipName, $depZipSizeMb) -ForegroundColor Cyan
            } else {
                Write-Host " -> Downloading $depZipName..." -ForegroundColor Cyan
            }
            Invoke-FileDownload -Uri $depZipUrl -OutFile $depZipPath -Headers $headers -TimeoutSec 180
            Expand-Archive -Path $depZipPath -DestinationPath $depExtractDir -Force

            $archDir = Get-ChildItem -Path $depExtractDir -Directory -Recurse -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -ieq $arch } | Select-Object -First 1
            if ($archDir) {
                $depFiles = @(Get-ChildItem -Path $archDir.FullName -File -ErrorAction SilentlyContinue |
                    Where-Object { $_.Extension -match '^\.(appx|msix)$' } | Select-Object -ExpandProperty FullName)
            } else {
                $depFiles = @(Get-ChildItem -Path $depExtractDir -File -Recurse -ErrorAction SilentlyContinue |
                    Where-Object { $_.Extension -match '^\.(appx|msix)$' -and $_.Name -match $arch } | Select-Object -ExpandProperty FullName)
            }
        }

        Write-Host " -> Installing Winget ($releaseTag) via Add-AppxPackage..." -ForegroundColor Cyan
        Write-Log "Installing Winget $releaseTag with $($depFiles.Count) $arch dependency package(s)..." "INFO"

        if ($depFiles.Count -gt 0) {
            try {
                Add-AppxPackage -Path $bundlePath -DependencyPath $depFiles -ErrorAction Stop
            } catch {
                # If a newer dependency version is already installed, install dependencies individually then the bundle
                Write-Log "Add-AppxPackage with -DependencyPath returned: $($_.Exception.Message). Retrying dependencies individually..." "WARNING"
                foreach ($dep in $depFiles) {
                    try { Add-AppxPackage -Path $dep -ErrorAction SilentlyContinue } catch {}
                }
                Add-AppxPackage -Path $bundlePath -ErrorAction Stop
            }
        } else {
            Add-AppxPackage -Path $bundlePath -ErrorAction Stop
        }

        # Give Windows a brief moment to register the winget.exe App Execution Alias
        $wingetExe = $null
        for ($try = 0; $try -lt 5; $try++) {
            $wingetExe = Resolve-WingetExecutable
            if ($wingetExe) { break }
            Start-Sleep -Seconds 1
        }

        if (-not $wingetExe) {
            throw "Winget AppX installation completed, but winget.exe could not be located afterwards."
        }

        Write-Host " -> Winget installed successfully ($wingetExe)." -ForegroundColor Green
        Write-Log "Winget installed successfully via GitHub release $releaseTag ($wingetExe)." "SUCCESS"
        return [PSCustomObject]@{
            Success      = $true
            WingetPath   = $wingetExe
            ErrorMessage = ""
        }
    } catch {
        $errMsg = $_.Exception.Message
        Write-Log "Winget bootstrap installation failed: $errMsg" "ERROR"
        return [PSCustomObject]@{
            Success      = $false
            WingetPath   = $null
            ErrorMessage = $errMsg
        }
    } finally {
        Remove-Item -Path $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Install-PowerShell7Bootstrap {
    param (
        [string]$WingetPath = "",
        [switch]$DryRun
    )

    $arch = Get-WindowsInstallArch
    if ($DryRun) {
        $via = if ($WingetPath) { "Winget (with GitHub $arch MSI fallback)" } else { "official GitHub $arch MSI" }
        Write-Host " -> [SIMULATION] Would install PowerShell 7 via $via." -ForegroundColor Yellow
        Write-Log "[SIMULATION] PowerShell 7 bootstrap install simulated via $via." "INFO"
        return [PSCustomObject]@{
            Success      = $true
            PwshPath     = (Resolve-PwshExecutable)
            Method       = "Simulation"
            ErrorMessage = ""
        }
    }

    # Path 1: Try Winget first if available
    if (-not [string]::IsNullOrWhiteSpace($WingetPath) -and (Test-Path -LiteralPath $WingetPath)) {
        try {
            Write-Host " -> Installing PowerShell 7 via Winget (Microsoft.PowerShell)..." -ForegroundColor Cyan
            Write-Log "Installing PowerShell 7 via Winget ($WingetPath)..." "INFO"
            $wgArgs = "install --id Microsoft.PowerShell --source winget --silent --disable-interactivity --accept-package-agreements --accept-source-agreements"
            $wgProc = Start-Process -FilePath $WingetPath -ArgumentList $wgArgs -NoNewWindow -Wait -PassThru
            $wgCode = [int]$wgProc.ExitCode
            $wgHex  = "0x$($wgCode.ToString('X8'))"
            Write-Log "Winget PowerShell 7 install exited with code $wgCode ($wgHex)." "INFO"

            # Give Windows a brief moment to register the pwsh.exe App Execution Alias (MSIX)
            $pwshExe = $null
            for ($try = 0; $try -lt 5; $try++) {
                $pwshExe = Resolve-PwshExecutable
                if ($pwshExe) { break }
                Start-Sleep -Seconds 1
            }
            if ($pwshExe) {
                Write-Host " -> PowerShell 7 installed successfully via Winget ($pwshExe)." -ForegroundColor Green
                Write-Log "PowerShell 7 installed successfully via Winget ($pwshExe)." "SUCCESS"
                return [PSCustomObject]@{
                    Success      = $true
                    PwshPath     = $pwshExe
                    Method       = "Winget"
                    ErrorMessage = ""
                }
            }
            Write-Host " -> Winget install returned exit code $wgCode ($wgHex). Falling back to official GitHub MSI..." -ForegroundColor Yellow
            Write-Log "Winget did not produce pwsh.exe (ExitCode: $wgCode / $wgHex); falling back to official GitHub MSI." "WARNING"
        } catch {
            Write-Host " -> Winget install failed ($($_.Exception.Message)). Falling back to official GitHub MSI..." -ForegroundColor Yellow
            Write-Log "Winget PowerShell 7 install threw: $($_.Exception.Message). Falling back to official GitHub MSI." "WARNING"
        }
    }

    # Path 2: Official signed GitHub MSI fallback (picks newest stable release that ships win-<arch>.msi)
    $tempDir = Join-Path -Path $env:TEMP -ChildPath ("WinDetox_Bootstrap_PS7_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null

    try {
        Enable-Tls12
        $headers = @{ "User-Agent" = "WinDetox-Script" }
        Write-Host " -> Fetching latest official PowerShell 7 MSI ($arch) from GitHub..." -ForegroundColor Cyan
        Write-Log "Fetching latest stable PowerShell 7 $arch MSI metadata from GitHub..." "INFO"

        $releases = Invoke-RestMethod -Uri "https://api.github.com/repos/PowerShell/PowerShell/releases?per_page=10" -Headers $headers -TimeoutSec 30 -ErrorAction Stop
        $msiPattern = "^PowerShell-.*-win-$([regex]::Escape($arch))\.msi$"
        $selectedRelease = $null
        $msiAsset = $null

        foreach ($rel in $releases) {
            if ($rel.prerelease -or $rel.draft) { continue }
            $candidate = $rel.assets | Where-Object { $_.name -match $msiPattern } | Select-Object -First 1
            if ($candidate) {
                $selectedRelease = $rel
                $msiAsset = $candidate
                break
            }
        }

        if (-not $msiAsset) {
            throw "Could not find a stable PowerShell 7 MSI matching '$msiPattern' in recent GitHub releases."
        }

        $msiPath = Join-Path -Path $tempDir -ChildPath $msiAsset.name
        Write-Host (" -> Downloading {0} ({1:N1} MB)..." -f $msiAsset.name, ($msiAsset.size / 1MB)) -ForegroundColor Cyan
        Invoke-FileDownload -Uri $msiAsset.browser_download_url -OutFile $msiPath -Headers $headers

        Write-Host " -> Installing PowerShell 7 ($($selectedRelease.tag_name)) silently via msiexec..." -ForegroundColor Cyan
        Write-Log "Installing PowerShell 7 MSI $($msiAsset.name)..." "INFO"

        $msiArgs = "/i `"$msiPath`" /qn /norestart ADD_EXPLORER_CONTEXT_MENU_OPENPOWERSHELL=1 ADD_PATH=1 ENABLE_PSREMOTING=0 REGISTER_MANIFEST=1"
        $msiProc = Start-Process -FilePath "msiexec.exe" -ArgumentList $msiArgs -Wait -PassThru
        $msiCode = [int]$msiProc.ExitCode
        Write-Log "msiexec PowerShell 7 install exited with code $msiCode." "INFO"

        if ($msiCode -ne 0 -and $msiCode -ne 3010) {
            throw "msiexec failed with exit code $msiCode."
        }
        if ($msiCode -eq 3010) {
            $Global:RebootReasons += "PowerShell 7 MSI installation requested a reboot"
        }

        $pwshExe = Resolve-PwshExecutable
        if (-not $pwshExe) {
            throw "PowerShell 7 MSI completed (ExitCode $msiCode), but pwsh.exe could not be located."
        }

        Write-Host " -> PowerShell 7 installed successfully ($pwshExe)." -ForegroundColor Green
        Write-Log "PowerShell 7 installed successfully via GitHub MSI $($selectedRelease.tag_name) ($pwshExe)." "SUCCESS"
        return [PSCustomObject]@{
            Success      = $true
            PwshPath     = $pwshExe
            Method       = "GitHubMSI"
            ErrorMessage = ""
        }
    } catch {
        $errMsg = $_.Exception.Message
        Write-Log "PowerShell 7 bootstrap installation failed: $errMsg" "ERROR"
        return [PSCustomObject]@{
            Success      = $false
            PwshPath     = $null
            Method       = "GitHubMSI"
            ErrorMessage = $errMsg
        }
    } finally {
        Remove-Item -Path $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-BootstrapFailureRecovery {
    param (
        [Parameter(Mandatory = $true)]
        [ValidateSet("Winget", "PowerShell7")]
        [string]$Component,
        [Parameter(Mandatory = $true)]
        [string]$ErrorMessage
    )

    Write-Host ""
    Write-Host "FAILED to install $Component." -ForegroundColor Red
    Write-Host "Raw error: $ErrorMessage" -ForegroundColor Yellow

    if ($Component -eq "Winget") {
        Write-Host "Manual download: https://github.com/microsoft/winget-cli/releases/latest" -ForegroundColor Gray
        $options = @(
            [PSCustomObject]@{ Key = "Retry";    Label = "Retry Winget installation"; Description = "Try downloading and installing Winget from GitHub again" },
            [PSCustomObject]@{ Key = "Store";    Label = "Open Microsoft Store (App Installer)"; Description = "Open the Store page so you can click Install manually, then re-check" },
            [PSCustomObject]@{ Key = "Continue"; Label = "Continue without Winget"; Description = "Proceed with maintenance (Winget update tasks will be skipped)" },
            [PSCustomObject]@{ Key = "Exit";     Label = "Exit script"; Description = "Stop now so you can resolve the network or installer issue first" }
        )
    } else {
        Write-Host "Manual download: https://github.com/PowerShell/PowerShell/releases" -ForegroundColor Gray
        $options = @(
            [PSCustomObject]@{ Key = "Retry";    Label = "Retry PowerShell 7 installation"; Description = "Try installing PowerShell 7 again" },
            [PSCustomObject]@{ Key = "Continue"; Label = "Continue in Windows PowerShell 5.1"; Description = "Run maintenance using built-in Windows PowerShell 5.1" },
            [PSCustomObject]@{ Key = "Exit";     Label = "Exit script"; Description = "Stop now so you can install PowerShell 7 manually" }
        )
    }

    $choice = Show-ChoiceMenu -Title "How would you like to proceed?" -Options $options
    if ($null -eq $choice) { return "Exit" }
    return $choice
}

function Invoke-PrerequisiteBootstrap {
    param (
        [string]$SimulateMissing = "None"
    )

    $isCore = ($PSVersionTable.PSEdition -eq "Core")
    $pwshPath = Resolve-PwshExecutable
    $wingetPath = Resolve-WingetExecutable

    $simDryRun = ($SimulateMissing -ne "None")
    if ($SimulateMissing -eq "Pwsh" -or $SimulateMissing -eq "Both") {
        $isCore = $false
        $pwshPath = $null
    }
    if ($SimulateMissing -eq "Winget" -or $SimulateMissing -eq "Both") {
        $wingetPath = $null
    }

    $needPwsh = (-not $isCore) -and (-not $pwshPath)
    $needWinget = (-not $wingetPath)

    if (-not $needPwsh -and -not $needWinget) {
        return [PSCustomObject]@{
            Action   = "Continue"
            PwshPath = $pwshPath
        }
    }

    if ($needPwsh -and $needWinget) {
        $title = "PREREQUISITES MISSING: PowerShell 7 & Winget"
        $subtitle = "Neither PowerShell 7 nor Winget (App Installer) was found on this PC."
        $options = @(
            [PSCustomObject]@{ Key = "Both";       Label = "Install both Winget and PowerShell 7 (Recommended)"; Description = "Installs official Winget first, then PowerShell 7, and switches this window to PS 7" },
            [PSCustomObject]@{ Key = "PwshOnly";   Label = "Install PowerShell 7 only"; Description = "Downloads official PowerShell 7 MSI from GitHub and switches this window to PS 7" },
            [PSCustomObject]@{ Key = "WingetOnly"; Label = "Install Winget only"; Description = "Installs official Winget from GitHub and continues in Windows PowerShell 5.1" },
            [PSCustomObject]@{ Key = "Skip";       Label = "Skip both and continue in Windows PowerShell 5.1"; Description = "Runs maintenance in PS 5.1 (Winget tasks will be skipped)" }
        )
    } elseif ($needPwsh) {
        $title = "PREREQUISITE MISSING: PowerShell 7"
        $subtitle = "Running in Windows PowerShell 5.1 and PowerShell 7 (pwsh.exe) is not installed."
        $options = @(
            [PSCustomObject]@{ Key = "PwshOnly"; Label = "Install PowerShell 7 and switch this window (Recommended)"; Description = "Installs via Winget (with GitHub MSI fallback) and relaunches in-place" },
            [PSCustomObject]@{ Key = "Skip";     Label = "Skip and continue in Windows PowerShell 5.1"; Description = "Runs maintenance using built-in Windows PowerShell 5.1" }
        )
    } else {
        $title = "PREREQUISITE MISSING: Winget (App Installer)"
        $subtitle = "Winget is not installed on this PC (required for 3rd-party app updates)."
        $options = @(
            [PSCustomObject]@{ Key = "WingetOnly"; Label = "Install Winget now (Recommended)"; Description = "Downloads official signed Winget bundle + dependencies from GitHub" },
            [PSCustomObject]@{ Key = "Skip";       Label = "Skip and continue without Winget"; Description = "Proceeds with maintenance (Winget update tasks will be skipped)" }
        )
    }

    $selection = Show-ChoiceMenu -Title $title -Subtitle $subtitle -Options $options
    if ($null -eq $selection) {
        Write-Log "User cancelled at prerequisite bootstrap menu." "INFO"
        return [PSCustomObject]@{ Action = "Exit"; PwshPath = $null }
    }
    if ($selection -eq "Skip") {
        Write-Log "User skipped missing prerequisite installation (Selection: Skip)." "INFO"
        return [PSCustomObject]@{ Action = "Continue"; PwshPath = $null }
    }

    # Step 1: Install Winget if requested
    if ($selection -eq "Both" -or $selection -eq "WingetOnly") {
        while ($true) {
            $wgResult = Install-WingetBootstrap -DryRun:$simDryRun
            if ($wgResult.Success) {
                $wingetPath = $wgResult.WingetPath
                break
            }

            $recovery = Invoke-BootstrapFailureRecovery -Component "Winget" -ErrorMessage $wgResult.ErrorMessage
            if ($recovery -eq "Retry") { continue }
            if ($recovery -eq "Store") {
                Write-Host " -> Opening Microsoft Store (App Installer)..." -ForegroundColor Cyan
                try { Start-Process "ms-windows-store://pdp/?productid=9NBLGGH4NNS1" } catch {}
                Clear-ConsoleInputBuffer
                Read-Host "Install 'App Installer' in the Microsoft Store, then press Enter to re-check"
                $wingetPath = Resolve-WingetExecutable
                if ($wingetPath) {
                    Write-Host " -> Winget detected ($wingetPath)." -ForegroundColor Green
                    Write-Log "Winget installed via Microsoft Store fallback ($wingetPath)." "SUCCESS"
                } else {
                    Write-Host " -> Winget still not detected. Continuing without Winget." -ForegroundColor Yellow
                    Write-Log "Winget still not detected after Microsoft Store fallback." "WARNING"
                }
                break
            }
            if ($recovery -eq "Exit") {
                return [PSCustomObject]@{ Action = "Exit"; PwshPath = $null }
            }
            # Continue without Winget
            break
        }
    }

    # Step 2: Install PowerShell 7 if requested
    if ($selection -eq "Both" -or $selection -eq "PwshOnly") {
        while ($true) {
            $psResult = Install-PowerShell7Bootstrap -WingetPath $wingetPath -DryRun:$simDryRun
            if ($psResult.Success) {
                $pwshPath = $psResult.PwshPath
                if ($simDryRun) {
                    Write-Host " -> [SIMULATION] Would hand off in-place to PowerShell 7 ($pwshPath) with -SkipBootstrap." -ForegroundColor Yellow
                    return [PSCustomObject]@{ Action = "Continue"; PwshPath = $null }
                }
                return [PSCustomObject]@{ Action = "RelaunchPwsh"; PwshPath = $pwshPath }
            }

            $recovery = Invoke-BootstrapFailureRecovery -Component "PowerShell7" -ErrorMessage $psResult.ErrorMessage
            if ($recovery -eq "Retry") { continue }
            if ($recovery -eq "Exit") {
                return [PSCustomObject]@{ Action = "Exit"; PwshPath = $null }
            }
            # Continue in PS 5.1
            break
        }
    }

    return [PSCustomObject]@{ Action = "Continue"; PwshPath = $null }
}

# ---------------------------------------------------------------------------
# WINDETOX STARTUP: CHECK ADMIN PRIVILEGES (SAFE ELEVATION WITH PS 5.1 FALLBACK)
# ---------------------------------------------------------------------------
if (-NOT ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole] "Administrator")) {
    $launchScriptPath = $PSCommandPath
    if (-not [string]::IsNullOrWhiteSpace($launchScriptPath) -and ($launchScriptPath -match '^([A-Za-z]):\\')) {
        try {
            $driveInfo = New-Object System.IO.DriveInfo($Matches[1])
            if ($driveInfo.DriveType -eq [System.IO.DriveType]::Network) {
                $stageDir = if ($env:LOCALAPPDATA) { Join-Path -Path $env:LOCALAPPDATA -ChildPath "WinDetox" } else { Join-Path -Path $env:TEMP -ChildPath "WinDetox" }
                New-Item -ItemType Directory -Path $stageDir -Force | Out-Null
                $stagedScript = Join-Path -Path $stageDir -ChildPath "windetox.ps1"
                Copy-Item -LiteralPath $launchScriptPath -Destination $stagedScript -Force -ErrorAction Stop
                $srcHash = (Get-FileHash -LiteralPath $launchScriptPath -Algorithm SHA256).Hash
                $dstHash = (Get-FileHash -LiteralPath $stagedScript -Algorithm SHA256).Hash
                if ($srcHash -ne $dstHash) {
                    throw "Staged copy SHA-256 verification failed."
                }
                Write-Host "WinDetox: Mapped network drive detected ($($Matches[1]):). Staged verified copy to $stagedScript for UAC elevation." -ForegroundColor Yellow
                $launchScriptPath = $stagedScript
            }
        } catch {
            Write-Warning "Could not stage WinDetox from mapped network drive ($($_.Exception.Message)); attempting direct elevation."
        }
    }

    $elevShell = Resolve-PwshExecutable
    if ($SimulateMissingPrereqs -eq "Pwsh" -or $SimulateMissingPrereqs -eq "Both") {
        $elevShell = $null
    }
    if (-not $elevShell) {
        $elevShell = "powershell.exe"
        Write-Warning "Administrator privileges required. PowerShell 7 not found; elevating in Windows PowerShell 5.1..."
    } else {
        Write-Warning "Administrator privileges required. Relaunching elevated in PowerShell 7 ($elevShell)..."
    }

    $argParts = @(
        "-NoProfile",
        "-ExecutionPolicy Bypass",
        "-File `"$launchScriptPath`""
    )
    if ($SkipBootstrap)   { $argParts += "-SkipBootstrap" }
    if ($SkipPwshHandoff) { $argParts += "-SkipPwshHandoff" }
    if (-not [string]::IsNullOrWhiteSpace($LogFilePath)) { $argParts += "-LogFilePath `"$LogFilePath`"" }
    if ($SimulateMissingPrereqs -ne "None") { $argParts += "-SimulateMissingPrereqs $SimulateMissingPrereqs" }

    try {
        Start-Process -FilePath $elevShell -ArgumentList ($argParts -join " ") -Verb RunAs -ErrorAction Stop
    } catch {
        Write-Host ""
        Write-Host "Administrator elevation was cancelled. Exiting without changes." -ForegroundColor Yellow
        exit 1
    }
    exit 0
}

# Resolve a verified writable log file path once elevated (with %LOCALAPPDATA%\WinDetox -> %TEMP% fallback)
if ([string]::IsNullOrWhiteSpace($LogFilePath)) {
    $defaultLogName = "{0}_WinDetox_Log_{1:yyyyMMdd-HHmm}.txt" -f $env:COMPUTERNAME, (Get-Date)
    $LogFileResolution = Resolve-WritableLogFilePath -PreferredDir $ScriptPath -FileName $defaultLogName
    $LogFile = $LogFileResolution.LogPath
}

# Auto-handoff in-place if elevated in PS 5.1 while PowerShell 7 is already installed (anti-loop protected)
if ((-not $SkipBootstrap) -and (-not $SkipPwshHandoff) -and ($PSVersionTable.PSEdition -ne "Core") -and ($SimulateMissingPrereqs -notin @("Pwsh", "Both"))) {
    $existingPwsh = Resolve-PwshExecutable
    if ($existingPwsh) {
        Write-Host "PowerShell 7 detected ($existingPwsh). Switching to PowerShell 7 in this window..." -ForegroundColor Cyan
        $handoffArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $PSCommandPath, "-SkipPwshHandoff", "-LogFilePath", $LogFile)
        if ($SimulateMissingPrereqs -ne "None") {
            $handoffArgs += @("-SimulateMissingPrereqs", $SimulateMissingPrereqs)
        }
        & $existingPwsh @handoffArgs
        exit $LASTEXITCODE
    }
}

$PsRuntimeLabel = "PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"
$PsRuntimeColor = if ($PSVersionTable.PSEdition -eq "Core") { "Green" } else { "Yellow" }
$VersionBadge   = if ($ScriptVersion -and $ScriptVersion -ne "dev") { " $ScriptVersion" } else { " (dev)" }
$BannerLine1    = "   WinDetox$VersionBadge"
$BannerLine2    = "   Update & Maintenance Script for Windows 11"
$BannerLine3    = "   $PsRuntimeLabel"
$BannerWidth    = [Math]::Max(48, ([Math]::Max($BannerLine1.Length, [Math]::Max($BannerLine2.Length, $BannerLine3.Length)) + 3))
$BannerBorder   = "=" * $BannerWidth
Set-ConsoleWindowTitle -Title "WinDetox$VersionBadge ($PsRuntimeLabel)"

Clear-Host
Write-Host $BannerBorder -ForegroundColor Cyan
Write-Host $BannerLine1 -ForegroundColor White
Write-Host $BannerLine2 -ForegroundColor Gray
Write-Host $BannerLine3 -ForegroundColor $PsRuntimeColor
Write-Host $BannerBorder -ForegroundColor Cyan
$logFallbackUsed = ($LogFileResolution -and $LogFileResolution.UsedFallback)
if (-not $logFallbackUsed -and (-not [string]::IsNullOrWhiteSpace($LogFilePath)) -and (-not [string]::IsNullOrWhiteSpace($ScriptPath))) {
    $resolvedLogDir = Split-Path -Parent $LogFile
    if ($resolvedLogDir -and ($resolvedLogDir.TrimEnd('\', '/') -ine $ScriptPath.TrimEnd('\', '/'))) {
        $logFallbackUsed = $true
    }
}
if ($logFallbackUsed) {
    Write-Host "Notice: Script folder is read-only; saving log file to: $LogFile" -ForegroundColor Yellow
}
if ([string]::IsNullOrWhiteSpace($LogFilePath)) {
    Write-Log "WinDetox$VersionBadge started." "INFO"
    if ($LogFileResolution -and $LogFileResolution.UsedFallback) {
        Write-Log "Script directory '$($LogFileResolution.PreferredDir)' was not writable ($($LogFileResolution.FallbackReason)); fell back to '$LogFile'." "WARNING"
    }
} else {
    Write-Log "WinDetox$VersionBadge resumed in $($PSVersionTable.PSEdition) $($PSVersionTable.PSVersion) after prerequisite bootstrap." "INFO"
}

# Prerequisite check & guided installer for missing Winget / PowerShell 7
if (-not $SkipBootstrap) {
    $BootstrapOutcome = Invoke-PrerequisiteBootstrap -SimulateMissing $SimulateMissingPrereqs
    if ($BootstrapOutcome.Action -eq "Exit") {
        Write-Host "Exiting as requested. No maintenance tasks were run." -ForegroundColor Yellow
        exit 0
    }
    if ($BootstrapOutcome.Action -eq "RelaunchPwsh" -and $BootstrapOutcome.PwshPath) {
        Write-Host "`nSwitching to PowerShell 7 in this window..." -ForegroundColor Cyan
        Write-Log "Handing off in-place to newly installed PowerShell 7 ($($BootstrapOutcome.PwshPath))." "INFO"
        & $BootstrapOutcome.PwshPath -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath -SkipBootstrap -LogFilePath $LogFile
        exit $LASTEXITCODE
    }
}

if ($PSVersionTable.PSEdition -ne "Core") {
    Write-Host ""
    Write-Host "WARNING: Running in fallback mode (Windows PowerShell $($PSVersionTable.PSVersion))." -ForegroundColor Yellow
    Write-Host "         For the best experience, install PowerShell 7 (pwsh)." -ForegroundColor Yellow
    Write-Log "Running in Windows PowerShell $($PSVersionTable.PSVersion) fallback mode." "WARNING"
}

Write-SystemLogHeader
$InstanceLock = Enter-SingleInstanceLock
if (-not $InstanceLock.Acquired) {
    Write-Log "Another WinDetox session is already running ($($InstanceLock.Name)). Exiting without changes." "WARNING"
    Write-Host ""
    Write-Host "Another WinDetox session is already running on this PC." -ForegroundColor Yellow
    Write-Host "Please finish or close the active WinDetox window before starting a new run." -ForegroundColor Yellow
    try {
        if (-not [Console]::IsInputRedirected) {
            Clear-ConsoleInputBuffer
            Read-Host -Prompt "Press Enter to close"
        }
    } catch {}
    exit 1
}
if ($InstanceLock.WasAbandoned) {
    Write-Log "Recovered abandoned single-instance mutex ($($InstanceLock.Name)) from a previous terminated run." "WARNING"
}

$QuickEditState = Disable-ConsoleQuickEdit
if ($QuickEditState.Changed) {
    Write-Log "Console QuickEdit mode disabled for unattended run." "INFO"
}
$WakeLockActive = $false

try {
$startupFreeBytes = Get-SystemDriveFreeBytes
if ($null -ne $startupFreeBytes -and $startupFreeBytes -lt 2GB) {
    $startupFreeStr = Format-ByteSize -Bytes $startupFreeBytes
    $sysDriveLabel = if ($env:SystemDrive) { $env:SystemDrive } else { "C:" }
    Write-Log "Low system drive free space detected before run ($sysDriveLabel free: $startupFreeStr; < 2 GB)." "WARNING"
    Write-Host ""
    Write-Host ("WARNING: Low free space on {0} ({1} free). Windows/App updates may fail (0x80070070)." -f $sysDriveLabel, $startupFreeStr) -ForegroundColor Yellow
    Write-Host "         Tip: Consider running 'Disk & Storage' tasks first to reclaim space." -ForegroundColor Yellow
}

# ===========================================================================
# PHASE 1: UP-FRONT INTERACTIVE CHECKLIST
# ===========================================================================
$Plan = Show-MaintenanceMenu
if ($null -eq $Plan) {
    Write-Log "User cancelled maintenance at startup menu." "INFO"
    Write-Host "Cancelled. No maintenance tasks were run." -ForegroundColor Yellow
    exit 0
}

$SelectedList = @()
if ($Plan.WindowsUpdate) {
    $wuDesc = if ($Plan.WuDrivers) { "WindowsUpdate(+Drivers)" } else { "WindowsUpdate(SoftwareOnly)" }
    $SelectedList += $wuDesc
}
if ($Plan.DefenderUpdates) { $SelectedList += "DefenderUpdates" }
if ($Plan.StoreUpdates)    { $SelectedList += "StoreUpdates" }
if ($Plan.OfficeUpdates)   { $SelectedList += "OfficeUpdates" }
if ($Plan.WingetUpdates) {
    $wgOpts = @()
    if ($Plan.WingetMachine) { $wgOpts += "Machine" }
    if ($Plan.WingetUser)    { $wgOpts += "User" }
    if ($wgOpts.Count -gt 0) {
        $SelectedList += ("Winget({0})" -f ($wgOpts -join ","))
    }
}
if ($Plan.WslUpdate)       { $SelectedList += "WSLUpdate" }
if ($Plan.WinSxsCleanup)   { $SelectedList += "WinSxSCleanup" }
if ($Plan.DiskCleanup) {
    $dcOpts = @()
    if ($Plan.CleanRecycleBin)      { $dcOpts += "RecycleBin" }
    if ($Plan.CleanPreviousWindows) { $dcOpts += "PreviousWindows" }
    $dcDesc = if ($dcOpts.Count -gt 0) { "DiskCleanup(+$($dcOpts -join ','))" } else { "DiskCleanup(SafeBaseOnly)" }
    $SelectedList += $dcDesc
}
if ($Plan.TempCacheSweep)  { $SelectedList += "TempCacheSweep" }
if ($Plan.SsdRetrim)       { $SelectedList += "SSDRetrim" }
if ($Plan.NtfsScan)        { $SelectedList += "NTFSScan" }
if ($Plan.DismCheck)       { $SelectedList += "DISM" }
if ($Plan.SfcScan)         { $SelectedList += "SFC" }

Write-Log ("Selected maintenance plan: {0}" -f ($SelectedList -join ", ")) "INFO"
Write-Host "Running selected tasks unattended: $($SelectedList -join ', ')" -ForegroundColor Cyan

# ===========================================================================
# PHASE 2: UNATTENDED EXECUTION
# ===========================================================================
$WakeLockActive = Enable-UnattendedWakeLock
if ($WakeLockActive) {
    Write-Log "System sleep prevention enabled for unattended run (SetThreadExecutionState)." "INFO"
}

# TASK 1: WINDOWS UPDATE
if ($Plan.WindowsUpdate) {
Invoke-MaintenanceTask -TaskName "Windows Update" -EstTime "5-15 Minutes" -Action {
    # 1. Check if Windows Update service is disabled
    $wuauserv = Get-Service -Name wuauserv -ErrorAction SilentlyContinue
    if ($wuauserv -and $wuauserv.StartType -eq 'Disabled') {
        Write-Log "Windows Update service (wuauserv) is disabled." "WARNING"
        Write-Host " -> Skipped: Windows Update service is disabled." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Skipped"
        return
    }

    # 2. Check for Group Policy disablement of manual updates
    $policyPath = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate"
    $disableAccess = (Get-ItemProperty -Path $policyPath -Name "DisableWindowsUpdateAccess" -ErrorAction SilentlyContinue).DisableWindowsUpdateAccess
    
    # Also check HKCU just in case it's a user policy
    $userPolicyPath = "HKCU:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate"
    $userDisableAccess = (Get-ItemProperty -Path $userPolicyPath -Name "DisableWindowsUpdateAccess" -ErrorAction SilentlyContinue).DisableWindowsUpdateAccess

    if ($disableAccess -eq 1 -or $userDisableAccess -eq 1) {
        Write-Log "Manual Windows Updates are disabled by Group Policy (DisableWindowsUpdateAccess)." "WARNING"
        Write-Host " -> Skipped: Manual Windows Updates are disabled by Group Policy." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Skipped"
        return
    }

    # 3. Check if updates are paused by the user
    $uxSettingsPath = "HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings"
    $PauseKeys = @("PauseUpdatesExpiryTime", "PauseQualityUpdatesEndTime", "PauseFeatureUpdatesEndTime")
    $pausedUntil = $null

    foreach ($Key in $PauseKeys) {
        $expiry = (Get-ItemProperty -Path $uxSettingsPath -Name $Key -ErrorAction SilentlyContinue).$Key
        if ($expiry) {
            try {
                $expiryDate = [datetime]$expiry
                if ($expiryDate -gt (Get-Date)) {
                    if ($null -eq $pausedUntil -or $expiryDate -gt $pausedUntil) {
                        $pausedUntil = $expiryDate
                    }
                }
            } catch {}
        }
    }
    
    if ($pausedUntil) {
        $formattedDate = $pausedUntil.ToString("yyyy-MM-dd HH:mm")
        Write-Log "Windows Updates are paused until $formattedDate." "WARNING"
        Write-Host " -> Skipped: Windows Updates are paused until $formattedDate." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Skipped"
        return
    }

    # 4. Ensure Microsoft Update ("Other Microsoft Products") catalog is registered when possible
    $muReg = Register-MicrosoftUpdateService
    if ($muReg.Available) {
        if ($muReg.NewlyRegistered) {
            Write-Log "Registered Microsoft Update service ('Receive updates for other Microsoft products')." "INFO"
            Write-Host " -> Enabled 'Receive updates for other Microsoft products' (Microsoft Update)." -ForegroundColor Cyan
        } else {
            Write-Log "Microsoft Update service ('Other Microsoft Products') is active." "INFO"
        }
    } else {
        Write-Log "Could not register Microsoft Update service ($($muReg.ErrorMessage)); falling back to default update server." "WARNING"
    }

    # 5. Respect Group Policy if Windows Update drivers are explicitly disabled
    $includeDrivers = [bool]$Plan.WuDrivers
    $excludeWuDrivers = (Get-ItemProperty -Path $policyPath -Name "ExcludeWUDriversInQualityUpdate" -ErrorAction SilentlyContinue).ExcludeWUDriversInQualityUpdate
    if ($includeDrivers -and $excludeWuDrivers -eq 1) {
        Write-Log "Group Policy (ExcludeWUDriversInQualityUpdate=1) disables Windows Update drivers; scanning Software updates only." "WARNING"
        Write-Host " -> Notice: Group Policy disables Windows Update drivers; scanning Software updates only." -ForegroundColor Yellow
        $includeDrivers = $false
    }

    $UpdateSession = New-Object -ComObject Microsoft.Update.Session
    $UpdateSearcher = $UpdateSession.CreateUpdateSearcher()
    if ($muReg.Available) {
        $UpdateSearcher.ServerSelection = 3 # ssOthers (Microsoft Update catalog)
        $UpdateSearcher.ServiceID = $muReg.ServiceId
    } else {
        $UpdateSearcher.ServerSelection = 0 # ssDefault
    }

    # WUA Search() does not support parentheses in criteria; filter BrowseOnly optional drivers in PowerShell below
    $searchCriteria = if ($includeDrivers) { "IsInstalled=0 and IsHidden=0" } else { "IsInstalled=0 and Type='Software' and IsHidden=0" }
    $scanLabel = if ($includeDrivers) { "Windows, Other Microsoft Products, and Driver/Firmware updates" } else { "Windows and Other Microsoft Product updates (Software only)" }

    Write-Log "Scanning for updates (Criteria: $searchCriteria, ServerSelection: $($UpdateSearcher.ServerSelection))..." "INFO"
    Write-Host "Scanning for $scanLabel..." -ForegroundColor Cyan

    try {
        $SearchResult = $UpdateSearcher.Search($searchCriteria)
    } catch {
        if ($UpdateSearcher.ServerSelection -eq 3) {
            Write-Log "Microsoft Update search failed ($($_.Exception.Message)); retrying with default Windows Update server." "WARNING"
            $UpdateSearcher.ServerSelection = 0
            $SearchResult = $UpdateSearcher.Search($searchCriteria)
        } else {
            throw
        }
    }

    if ($SearchResult.Updates.Count -eq 0) {
        Write-Log "No new updates found." "INFO"
        Write-Host " -> System is up to date." -ForegroundColor Green
        return
    }

    Write-Log "Found $($SearchResult.Updates.Count) raw update candidate(s) from Windows Update:" "INFO"
    $UpdatesToInstall = New-Object -ComObject Microsoft.Update.UpdateColl
    $QueuedTitles = @()
    $SkippedOptionalDrivers = 0

    foreach ($Update in $SearchResult.Updates) {
        $title = $Update.Title
        $isDriver = ([int]$Update.Type -eq 2) # 1 = utSoftware, 2 = utDriver

        if ($isDriver) {
            $isBrowseOnly = $false
            try { $isBrowseOnly = [bool]$Update.BrowseOnly } catch {}
            if ($isBrowseOnly) {
                $SkippedOptionalDrivers++
                Write-Log "  Skipped optional driver (BrowseOnly=True): $title" "INFO"
                continue
            }
        }

        $kbIds = @()
        try {
            foreach ($kb in $Update.KBArticleIDs) { $kbIds += "KB$kb" }
        } catch {}
        $kbSuffix = if ($kbIds.Count -gt 0) { " [$($kbIds -join ', ')]" } else { "" }

        $typePrefix = if ($isDriver) { "[Driver/Firmware] " } else { "" }
        Write-Log "  Available: $typePrefix$title$kbSuffix" "INFO"
        Write-Host "  - $typePrefix$title$kbSuffix" -ForegroundColor Gray
        if (-not $Update.EulaAccepted) { $Update.AcceptEula() }
        $UpdatesToInstall.Add($Update) | Out-Null
        $QueuedTitles += "$typePrefix$title$kbSuffix"
    }

    if ($SkippedOptionalDrivers -gt 0) {
        Write-Log "Skipped $SkippedOptionalDrivers optional (BrowseOnly) driver update(s)." "INFO"
    }

    if ($UpdatesToInstall.Count -eq 0) {
        Write-Log "System is up to date ($SkippedOptionalDrivers optional driver(s) skipped)." "INFO"
        Write-Host " -> System is up to date." -ForegroundColor Green
        return
    }

    Write-Log "Downloading $($UpdatesToInstall.Count) update(s)..." "INFO"
    Write-Host "Downloading $($UpdatesToInstall.Count) update(s)..." -ForegroundColor Cyan
    $Downloader = $UpdateSession.CreateUpdateDownloader()
    $Downloader.Updates = $UpdatesToInstall
    $Downloader.Download() | Out-Null

    Write-Log "Installing $($UpdatesToInstall.Count) update(s)..." "INFO"
    Write-Host "Installing $($UpdatesToInstall.Count) update(s)..." -ForegroundColor Cyan
    $Installer = $UpdateSession.CreateUpdateInstaller()
    $Installer.Updates = $UpdatesToInstall
    $Result = $Installer.Install()

    if ($Result.RebootRequired) {
        $Global:RebootReasons += "Windows Update requires a reboot"
        Write-Log "Windows Update indicated a reboot is required." "WARNING"
    }

    $wuResultNames = @{ 0 = "NotStarted"; 1 = "InProgress"; 2 = "Succeeded"; 3 = "SucceededWithErrors"; 4 = "Failed"; 5 = "Aborted" }
    $installedCount = 0
    $failedCount = 0

    for ($i = 0; $i -lt $UpdatesToInstall.Count; $i++) {
        $itemRes = $Result.GetUpdateResult($i)
        $itemCode = [int]$itemRes.ResultCode
        $itemHrHex = "0x$(([int]$itemRes.HResult).ToString('X8'))"
        $itemLabel = if ($wuResultNames.ContainsKey($itemCode)) { $wuResultNames[$itemCode] } else { "Code $itemCode" }
        $uTitle = $QueuedTitles[$i]

        if ($itemCode -eq 2) {
            $installedCount++
            Write-Log "  Installed: $uTitle" "SUCCESS"
            if ($uTitle -match 'KB2267602') {
                $Global:DefenderUpdatedByWu = $true
            }
        } else {
            $failedCount++
            Write-Log "  Failed ($itemLabel, HResult: $itemHrHex): $uTitle" "WARNING"
        }
    }

    if ($Result.ResultCode -eq 2) {
        $SuccessMsg = "Successfully installed $installedCount update(s)."
        Write-Log $SuccessMsg "SUCCESS"
        Write-Host " -> $SuccessMsg" -ForegroundColor Green
    } elseif ($Result.ResultCode -eq 3) {
        $WarnMsg = "Windows Update completed with partial errors ($installedCount succeeded, $failedCount failed)."
        Write-Log $WarnMsg "WARNING"
        Write-Host " -> Warning: $WarnMsg Check log for per-update HResults." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Warning"
    } else {
        throw "Windows Update failed with Result Code $($Result.ResultCode) ($installedCount succeeded, $failedCount failed)."
    }
}
}

# TASK 1B: MICROSOFT DEFENDER DEFINITIONS
if ($Plan.DefenderUpdates) {
Invoke-MaintenanceTask -TaskName "Microsoft Defender Definitions" -EstTime "5-20 Seconds" -Action {
    $mpStatus = $null
    try {
        $mpStatus = Get-MpComputerStatus -ErrorAction Stop
    } catch {
        Write-Log "Could not query Microsoft Defender status ($($_.Exception.Message)). Skipping." "WARNING"
        Write-Host " -> Skipped: Microsoft Defender status unavailable." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Skipped"
        return
    }

    $runningMode = if ($mpStatus.AMRunningMode) { "$($mpStatus.AMRunningMode)" } else { "" }
    if ((-not $mpStatus.AMServiceEnabled) -or (-not $mpStatus.AntivirusEnabled) -or ($runningMode -in @("Disabled", "Not running"))) {
        Write-Log "Microsoft Defender Antivirus is inactive (AMServiceEnabled=$($mpStatus.AMServiceEnabled), AntivirusEnabled=$($mpStatus.AntivirusEnabled), Mode=$runningMode). Skipping." "INFO"
        Write-Host " -> Skipped: Microsoft Defender Antivirus is not active (3rd-party AV or disabled)." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Skipped"
        return
    }

    $beforeSig = if ($mpStatus.AntivirusSignatureVersion) { "$($mpStatus.AntivirusSignatureVersion)" } else { "Unknown" }

    if ($Global:DefenderUpdatedByWu) {
        Write-Log "Microsoft Defender definitions were just updated via Windows Update KB2267602 (Version: $beforeSig). Skipping duplicate CDN check." "INFO"
        Write-Host " -> Defender definitions were just updated via Windows Update ($beforeSig)." -ForegroundColor Green
        return
    }

    Write-Log "Current Defender Antivirus signature version: $beforeSig (Mode: $runningMode)" "INFO"
    Write-Host "Updating Microsoft Defender definitions (current: $beforeSig, 90s timeout)..." -ForegroundColor Cyan

    $defResult = Invoke-DefenderSignatureUpdateWithTimeout -TimeoutSeconds 90
    if ($defResult.TimedOut) {
        Write-Log "Microsoft Defender signature update timed out after 90 seconds (via $($defResult.Method)); continuing maintenance." "WARNING"
        Write-Host " -> Warning: Defender signature check timed out after 90 seconds; continuing." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Warning"
        return
    }
    if ($defResult.ExitCode -ne 0) {
        $errDetail = if ($defResult.StdErr) { " ($($defResult.StdErr))" } elseif ($defResult.StdOut) { " ($($defResult.StdOut))" } else { "" }
        throw "Defender signature update via $($defResult.Method) failed with exit code $($defResult.ExitCode)$errDetail"
    }

    $updatedVia = $defResult.Method
    $afterStatus = Get-MpComputerStatus -ErrorAction SilentlyContinue
    $afterSig = if ($afterStatus -and $afterStatus.AntivirusSignatureVersion) { "$($afterStatus.AntivirusSignatureVersion)" } else { $beforeSig }

    if ($afterSig -ne $beforeSig) {
        Write-Log "Microsoft Defender definitions updated via ${updatedVia}: $beforeSig -> $afterSig" "SUCCESS"
        Write-Host " -> Defender definitions updated: $beforeSig -> $afterSig" -ForegroundColor Green
    } else {
        Write-Log "Microsoft Defender definitions are already up to date ($afterSig) via $updatedVia." "INFO"
        Write-Host " -> Defender definitions are up to date ($afterSig)." -ForegroundColor Green
    }
}
}

# TASK 2: STORE UPDATES
if ($Plan.StoreUpdates) {
Invoke-MaintenanceTask -TaskName "Microsoft Store Updates" -EstTime "2-5 Minutes" -Action {
    $installSvc = Get-Service -Name "InstallService" -ErrorAction SilentlyContinue
    if ($installSvc -and $installSvc.StartType -eq "Disabled") {
        Write-Log "Microsoft Store Install Service (InstallService) is disabled. Skipping." "WARNING"
        Write-Host " -> Skipped: Microsoft Store Install Service is disabled." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Skipped"
        return
    }

    # Helper scriptblock to snapshot installed AppX package versions cleanly in both PS 5.1 and pwsh 7
    $GetAppxSnapshot = {
        $map = @{}
        try {
            $pkgs = @(Get-AppxPackage -ErrorAction Stop)
            foreach ($p in $pkgs) {
                $key = "{0}|{1}" -f $p.Name, $p.Architecture
                $map[$key] = [PSCustomObject]@{
                    Name         = $p.Name
                    Architecture = $p.Architecture
                    Version      = $p.Version
                }
            }
        } catch {
            Write-Log "Could not snapshot AppX packages: $($_.Exception.Message)" "WARNING"
        }
        return $map
    }

    $BeforeAppx = & $GetAppxSnapshot
    $ScanStart = (Get-Date).AddSeconds(-1)

    Write-Log "Triggering native Microsoft Store update scan..." "INFO"
    Write-Host "Scanning Microsoft Store for app updates..." -ForegroundColor Cyan

    $Namespace = "Root\cimv2\mdm\dmmap"
    $ClassName = "MDM_EnterpriseModernAppManagement_AppManagement01"

    try {
        $CimInstance = Get-CimInstance -Namespace $Namespace -ClassName $ClassName -ErrorAction Stop
        Invoke-CimMethod -InputObject $CimInstance -MethodName UpdateScanMethod -ErrorAction Stop | Out-Null
    } catch {
        throw "Failed to trigger Store updates natively: $($_.Exception.Message)"
    }

    Write-Log "Store update scan triggered and returned via MDM CIM." "INFO"

    # Inspect Microsoft-Windows-Store/Operational events produced by this scan
    # Retry briefly (up to 3s total) to account for ETW event flush delay after UpdateScanMethod returns
    $FoundPackages = 0
    $SawNoUpdates = $false
    $SawZeroScan = $false
    $UsedCooldownCache = $false

    for ($attempt = 1; $attempt -le 4; $attempt++) {
        if ($attempt -gt 1) {
            Start-Sleep -Seconds 1
        }

        $StoreEvents = @()
        try {
            $StoreEvents = @(Get-WinEvent -FilterHashtable @{
                LogName   = "Microsoft-Windows-Store/Operational"
                StartTime = $ScanStart
            } -ErrorAction SilentlyContinue)
        } catch {
            $StoreEvents = @()
        }

        $FoundPackages = 0
        $SawNoUpdates = $false
        $SawZeroScan = $false
        $UsedCooldownCache = $false

        foreach ($ev in $StoreEvents) {
            $msg = $ev.Message
            if ([string]::IsNullOrWhiteSpace($msg) -and $ev.Properties) {
                $msg = ($ev.Properties | ForEach-Object { $_.Value }) -join " "
            }
            if ([string]::IsNullOrWhiteSpace($msg)) { continue }

            if ($msg -match 'WU scan found (\d+) packages') {
                $count = [int]$Matches[1]
                if ($count -eq 0) { $SawZeroScan = $true }
                if ($count -gt $FoundPackages) { $FoundPackages = $count }
            }
            if ($msg -match 'No updates found\.') {
                $SawNoUpdates = $true
            }
            if ($msg -match 'IsOnline\s*=\s*false|cooldown period') {
                $UsedCooldownCache = $true
            }
        }

        if ($FoundPackages -gt 0 -or $SawNoUpdates -or $SawZeroScan) {
            break
        }
    }

    $WriteStoreInteractiveNote = {
        Write-Host " -> Note: Some Store apps (staged rollouts, account-linked apps, or open apps) are withheld from" -ForegroundColor Gray
        Write-Host "    background scans; open Microsoft Store -> Downloads -> Check for updates to catch any extras." -ForegroundColor Gray
    }

    # Fast exit when the Store scan confirmed 0 updates were queued
    if ($FoundPackages -eq 0 -and ($SawNoUpdates -or $SawZeroScan)) {
        if ($UsedCooldownCache) {
            Write-Log "Microsoft Store scan found 0 updates (Store used recent cooldown cache)." "INFO"
            Write-Host " -> Microsoft Store apps are up to date (recent scan cache)." -ForegroundColor Green
        } else {
            Write-Log "Microsoft Store scan found 0 updates." "INFO"
            Write-Host " -> Microsoft Store apps are up to date." -ForegroundColor Green
        }
        & $WriteStoreInteractiveNote
        return
    }

    if ($FoundPackages -gt 0) {
        Write-Log "Microsoft Store queued $FoundPackages update(s). Monitoring InstallService and AppX deployment..." "INFO"
        Write-Host " -> Store queued $FoundPackages update(s). Waiting for background installation..." -ForegroundColor Cyan
    } else {
        Write-Log "Store event details unavailable; monitoring InstallService for background activity..." "INFO"
        Write-Host " -> Monitoring Microsoft Store background installation..." -ForegroundColor Cyan
    }

    # Monitor dedicated InstallService PID CPU and Store/AppX deployment events until idle
    $Timeout = (Get-Date).AddMinutes(10)
    $TimedOut = $false
    $QuietChecks = 0
    $QuietTarget = if ($FoundPackages -gt 0) { 5 } else { 3 } # 15s when updates queued, 9s otherwise
    $LastEventCheck = Get-Date
    $LastProgressNotice = Get-Date
    $LastSvcCpu = $null

    $GetInstallServiceCpu = {
        try {
            $svcObj = Get-CimInstance -ClassName Win32_Service -Filter "Name='InstallService'" -ErrorAction SilentlyContinue
            if ($svcObj -and $svcObj.ProcessId -gt 0) {
                $p = Get-Process -Id $svcObj.ProcessId -ErrorAction SilentlyContinue
                if ($p) { return [double]$p.CPU }
            }
        } catch {}
        return $null
    }

    $LastSvcCpu = & $GetInstallServiceCpu

    while ($true) {
        Start-Sleep -Seconds 3
        $Now = Get-Date

        $IsActive = $false

        # 1. Check CPU delta of the dedicated InstallService svchost process
        $CurrentSvcCpu = & $GetInstallServiceCpu
        if ($null -ne $CurrentSvcCpu -and $null -ne $LastSvcCpu) {
            if (($CurrentSvcCpu - $LastSvcCpu) -ge 0.1) {
                $IsActive = $true
            }
        }
        $LastSvcCpu = $CurrentSvcCpu

        # 2. Check recent AppX deployment activity (install/stage/register operations)
        if (-not $IsActive) {
            try {
                $appxEv = @(Get-WinEvent -FilterHashtable @{
                    LogName   = "Microsoft-Windows-AppXDeploymentServer/Operational"
                    StartTime = $LastEventCheck
                } -ErrorAction SilentlyContinue)
                if ($appxEv.Count -gt 0) {
                    $IsActive = $true
                }
            } catch {}
        }

        $LastEventCheck = $Now

        if ($IsActive) {
            $QuietChecks = 0
        } else {
            $QuietChecks++
        }

        if ($QuietChecks -ge $QuietTarget) {
            break
        }

        if ($Now -ge $Timeout) {
            $TimedOut = $true
            break
        }

        if (($Now - $LastProgressNotice).TotalSeconds -ge 15) {
            Write-Host " -> Microsoft Store background installation still active..." -ForegroundColor Gray
            $LastProgressNotice = $Now
        }
    }

    # Diff installed AppX versions before vs. after to log updated Store apps
    $AfterAppx = & $GetAppxSnapshot
    $UpdatedApps = @()
    foreach ($key in $AfterAppx.Keys) {
        $afterPkg = $AfterAppx[$key]
        if ($BeforeAppx.ContainsKey($key)) {
            $beforePkg = $BeforeAppx[$key]
            if ($beforePkg.Version -ne $afterPkg.Version) {
                $UpdatedApps += [PSCustomObject]@{
                    Name       = $afterPkg.Name
                    OldVersion = $beforePkg.Version
                    NewVersion = $afterPkg.Version
                }
            }
        } else {
            $UpdatedApps += [PSCustomObject]@{
                Name       = $afterPkg.Name
                OldVersion = "New"
                NewVersion = $afterPkg.Version
            }
        }
    }

    foreach ($app in $UpdatedApps) {
        Write-Log ("  Updated Store app: {0} ({1} -> {2})" -f $app.Name, $app.OldVersion, $app.NewVersion) "SUCCESS"
    }

    if ($TimedOut) {
        Write-Log "Timed out waiting for Microsoft Store background installation after 10 minutes ($($UpdatedApps.Count) app(s) updated so far)." "WARNING"
        Write-Host " -> Warning: Store updates still active after 10 minutes ($($UpdatedApps.Count) updated so far)." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Warning"
        return
    }

    if ($UpdatedApps.Count -gt 0) {
        Write-Log "Microsoft Store updates completed: $($UpdatedApps.Count) app(s) updated." "SUCCESS"
        Write-Host " -> Microsoft Store updated $($UpdatedApps.Count) app(s)." -ForegroundColor Green
    } else {
        Write-Log "Microsoft Store background update process completed (0 version changes detected)." "INFO"
        Write-Host " -> Microsoft Store background updates finished." -ForegroundColor Green
    }
    & $WriteStoreInteractiveNote
}
}

# TASK 3: OFFICE 365 UPDATES
if ($Plan.OfficeUpdates) {
Invoke-MaintenanceTask -TaskName "Office 365 Updates" -EstTime "5-10 Minutes" -Action {
    # Locate Click-To-Run registry root (supports native x64/ARM64 and 32-bit fallback)
    $C2RRoot = @(
        "HKLM:\SOFTWARE\Microsoft\Office\ClickToRun",
        "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Office\ClickToRun"
    ) | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $C2RRoot) { $C2RRoot = "HKLM:\SOFTWARE\Microsoft\Office\ClickToRun" }

    $ConfigPath = Join-Path -Path $C2RRoot -ChildPath "Configuration"
    $UpdateScenarioPath = Join-Path -Path $C2RRoot -ChildPath "Scenario\UPDATE"
    $ClientFolder = (Get-ItemProperty -Path $ConfigPath -Name "ClientFolder" -ErrorAction SilentlyContinue).ClientFolder

    # Define standard fallback paths in case registry fails or is missing
    $PossiblePaths = @(
        if ($ClientFolder) { Join-Path -Path $ClientFolder -ChildPath "OfficeC2RClient.exe" },
        "$env:ProgramFiles\Common Files\microsoft shared\ClickToRun\OfficeC2RClient.exe",
        "${env:ProgramFiles(x86)}\Common Files\microsoft shared\ClickToRun\OfficeC2RClient.exe"
    ) | Where-Object { $_ -and (Test-Path $_) }

    $UpdaterPath = $PossiblePaths | Select-Object -First 1

    if (-not $UpdaterPath) {
        Write-Log "Office updater (OfficeC2RClient.exe) not found on system. Skipping." "INFO"
        Write-Host " -> Skipped: Office updater not found." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Skipped"
        return
    }

    # Check if the ClickToRunSvc Windows service is disabled
    $c2rSvc = Get-Service -Name "ClickToRunSvc" -ErrorAction SilentlyContinue
    if ($c2rSvc -and $c2rSvc.StartType -eq "Disabled") {
        Write-Log "Office Click-to-Run service (ClickToRunSvc) is disabled. Skipping." "WARNING"
        Write-Host " -> Skipped: Office Click-to-Run service is disabled." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Skipped"
        return
    }

    # Warn if Office apps are open since forceappshutdown=true may close them when an update installs
    $OfficeAppNames = @("WINWORD", "EXCEL", "OUTLOOK", "POWERPNT", "ONENOTE", "MSPUB", "MSACCESS", "VISIO", "WINPROJ")
    $OpenOfficeApps = @(Get-Process -Name $OfficeAppNames -ErrorAction SilentlyContinue | Select-Object -ExpandProperty ProcessName -Unique)
    if ($OpenOfficeApps.Count -gt 0) {
        $AppList = $OpenOfficeApps -join ", "
        Write-Log "Open Office application(s) detected before update check: $AppList (forceappshutdown=true is enabled)." "WARNING"
        Write-Host " -> Notice: Open Office app(s) detected ($AppList). They may close automatically if an update applies." -ForegroundColor Yellow
    }

    $InitialVersion = (Get-ItemProperty -Path $ConfigPath -Name "VersionToReport" -ErrorAction SilentlyContinue).VersionToReport
    $PrevScenarioId = (Get-ItemProperty -Path $UpdateScenarioPath -Name "ScenarioInstanceID" -ErrorAction SilentlyContinue).ScenarioInstanceID
    Write-Log "Current Office Version: $InitialVersion" "INFO"
    Write-Log "Triggering Office Update check..." "INFO"
    Write-Host "Checking for Office 365 updates (current: $InitialVersion)..." -ForegroundColor Cyan

    # Trigger Office Click-To-Run update check
    $TriggerProc = Start-Process -FilePath $UpdaterPath -ArgumentList "/update user updatepromptuser=false displaylevel=false forceappshutdown=true" -Wait -PassThru
    if ($TriggerProc.ExitCode -ne 0) {
        Write-Log "OfficeC2RClient.exe exited with code $($TriggerProc.ExitCode)." "WARNING"
    }

    Write-Log "Monitoring Office Click-to-Run UPDATE scenario via registry..." "INFO"

    # Phase 1: Wait up to 30 seconds for ExecutingScenario to start OR ScenarioInstanceID to change
    $StartDeadline = (Get-Date).AddSeconds(30)
    $ScenarioDetected = $false
    while ((Get-Date) -lt $StartDeadline) {
        $ExecScenario = (Get-ItemProperty -Path $C2RRoot -Name "ExecutingScenario" -ErrorAction SilentlyContinue).ExecutingScenario
        $CurrentScenarioId = (Get-ItemProperty -Path $UpdateScenarioPath -Name "ScenarioInstanceID" -ErrorAction SilentlyContinue).ScenarioInstanceID

        if (-not [string]::IsNullOrWhiteSpace($ExecScenario)) {
            $ScenarioDetected = $true
            Write-Log "Office Click-to-Run scenario active: $ExecScenario" "INFO"
            break
        }
        if ($CurrentScenarioId -and $CurrentScenarioId -ne $PrevScenarioId) {
            $ScenarioDetected = $true
            Write-Log "Office Click-to-Run UPDATE scenario completed quickly (ScenarioInstanceID changed)." "INFO"
            break
        }
        Start-Sleep -Seconds 1
    }

    if (-not $ScenarioDetected) {
        Write-Log "No active Office Click-to-Run scenario change detected within 30s; checking final status." "INFO"
    }

    # Phase 2: Wait until ExecutingScenario clears (up to 15 minutes for large updates)
    $Timeout = (Get-Date).AddMinutes(15)
    $TimedOut = $false
    $LastProgressNotice = Get-Date
    while ($true) {
        $ExecScenario = (Get-ItemProperty -Path $C2RRoot -Name "ExecutingScenario" -ErrorAction SilentlyContinue).ExecutingScenario
        if ([string]::IsNullOrWhiteSpace($ExecScenario)) {
            break
        }
        if ((Get-Date) -ge $Timeout) {
            $TimedOut = $true
            break
        }
        if (((Get-Date) - $LastProgressNotice).TotalSeconds -ge 15) {
            Write-Host " -> Office update still running ($ExecScenario)..." -ForegroundColor Gray
            $LastProgressNotice = Get-Date
        }
        Start-Sleep -Seconds 3
    }

    if ($TimedOut) {
        Write-Log "Timed out waiting for Office Click-to-Run scenario '$ExecScenario' after 15 minutes." "WARNING"
        Write-Host " -> Warning: Office update is still running in the background (timed out after 15 minutes)." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Warning"
        return
    }

    # Inspect official Click-To-Run completion status and final version
    $C2RState = Get-ItemProperty -Path $C2RRoot -ErrorAction SilentlyContinue
    $LastScenario = $C2RState.LastScenario
    $LastScenarioResult = $C2RState.LastScenarioResult
    $LastUpdateError = (Get-ItemProperty -Path $UpdateScenarioPath -Name "LastUpdateError" -ErrorAction SilentlyContinue).LastUpdateError
    $FinalVersion = (Get-ItemProperty -Path $ConfigPath -Name "VersionToReport" -ErrorAction SilentlyContinue).VersionToReport

    Write-Log "Office Click-to-Run finished (LastScenario: $LastScenario, LastScenarioResult: $LastScenarioResult, LastUpdateError: $LastUpdateError)." "INFO"

    $HasUpdateError = ($null -ne $LastUpdateError) -and ("$LastUpdateError".Trim() -ne "") -and ("$LastUpdateError".Trim() -ne "0")
    $ScenarioFailed = ($LastScenario -eq "UPDATE") -and (
        ($LastScenarioResult -and $LastScenarioResult -ne "Success") -or
        $HasUpdateError
    )

    if ($ScenarioFailed) {
        throw "Office update reported failure (LastScenarioResult: '$LastScenarioResult', LastUpdateError: $LastUpdateError)."
    }

    if ($InitialVersion -eq $FinalVersion) {
        Write-Log "Office is already up to date (Version: $FinalVersion)." "INFO"
        Write-Host " -> Office is already up to date (Version: $FinalVersion)." -ForegroundColor Green
    } else {
        Write-Log "Office successfully updated from $InitialVersion to $FinalVersion." "SUCCESS"
        Write-Host " -> Office updated from $InitialVersion to $FinalVersion." -ForegroundColor Green
    }
}
}

# TASK 4A: WINGET MACHINE-SCOPE UPDATES (ADMIN / ELEVATED)
if ($Plan.WingetMachine) {
    Invoke-WingetScopePass -Scope "machine" -TaskName "Winget Apps (Machine/Admin)"
}

# TASK 4B: WINGET USER-SCOPE & PORTABLE UPDATES (NON-ELEVATED STANDARD USER)
if ($Plan.WingetUser) {
    Invoke-WingetScopePass -Scope "user" -TaskName "Winget Apps (User)" -RunAsStandardUser
}

# TASK 4C: WSL PLATFORM & KERNEL UPDATE (ADVANCED GROUP - RUN BEFORE CLEANUP)
if ($Plan.WslUpdate) {
Invoke-MaintenanceTask -TaskName "WSL Platform & Kernel Update" -EstTime "10-60 Seconds" -Action {
    $beforeWsl = Get-WslVersionState
    if (-not $beforeWsl.Installed) {
        Write-Log "WSL is not installed or enabled on this PC (ExitCode: $($beforeWsl.ExitCode)). Skipping." "INFO"
        Write-Host " -> Skipped: WSL is not installed on this PC." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Skipped"
        return
    }

    Write-Log "Current WSL version: $($beforeWsl.WslVersion) | Kernel: $($beforeWsl.KernelVersion)" "INFO"
    Write-Host "Checking for WSL updates (current: WSL $($beforeWsl.WslVersion), Kernel $($beforeWsl.KernelVersion))..." -ForegroundColor Cyan

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $beforeWsl.WslPath
    $psi.Arguments = "--update"
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $psi.EnvironmentVariables["WSL_UTF8"] = "1"

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $proc.Start() | Out-Null

    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
    $stderrTask = $proc.StandardError.ReadToEndAsync()
    $proc.WaitForExit()

    $stdout = ($stdoutTask.GetAwaiter().GetResult() -replace "`0", "").Trim()
    $stderr = ($stderrTask.GetAwaiter().GetResult() -replace "`0", "").Trim()
    $exitCode = [int]$proc.ExitCode
    $proc.Dispose()

    foreach ($ln in ($stdout -split "`r?`n")) {
        $t = $ln.Trim()
        if ($t) {
            Write-Log "  [wsl --update] $t" "INFO"
            Write-Host "  $t" -ForegroundColor Gray
        }
    }

    if ($exitCode -ne 0) {
        $errDetail = if ($stderr) { " ($stderr)" } else { "" }
        throw "wsl.exe --update exited with code $exitCode$errDetail"
    }

    $afterWsl = Get-WslVersionState
    if ($afterWsl.Installed -and ($afterWsl.WslVersion -ne $beforeWsl.WslVersion -or $afterWsl.KernelVersion -ne $beforeWsl.KernelVersion)) {
        Write-Log "WSL updated: WSL $($beforeWsl.WslVersion) -> $($afterWsl.WslVersion), Kernel $($beforeWsl.KernelVersion) -> $($afterWsl.KernelVersion)." "SUCCESS"
        Write-Host " -> WSL updated: $($beforeWsl.WslVersion) -> $($afterWsl.WslVersion) (Kernel: $($afterWsl.KernelVersion))." -ForegroundColor Green
    } else {
        Write-Log "WSL is already up to date (WSL $($beforeWsl.WslVersion), Kernel $($beforeWsl.KernelVersion))." "INFO"
        Write-Host " -> WSL is already up to date (WSL $($beforeWsl.WslVersion))." -ForegroundColor Green
    }
}
}

# ===========================================================================
# GROUP 2 (+ ADVANCED CLEANUP): WINSXS, DISK CLEANUP, TEMP SWEEP, & SSD TRIM
# ===========================================================================

# TASK 5A: WINSXS COMPONENT STORE CLEANUP (ADVANCED GROUP - SMART ANALYZE FIRST)
if ($Plan.WinSxsCleanup) {
Invoke-MaintenanceTask -TaskName "WinSxS Component Store Cleanup" -EstTime "1-5 Minutes" -Action {
    $srvReboot = Test-IsServicingRebootPending
    if ($srvReboot.Pending) {
        $Global:RebootReasons += "Pending Windows servicing reboot must complete before WinSxS Component Store Cleanup"
        Write-Log "Deferred WinSxS Component Store Cleanup because a Windows servicing reboot is pending ($($srvReboot.Summary)). Reboot first, then re-run." "WARNING"
        Write-Host " -> Deferred: A Windows servicing reboot is pending. Reboot first, then re-run WinSxS cleanup." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Warning"
        return
    }

    Write-Log "Running DISM /AnalyzeComponentStore /English..." "INFO"
    Write-Host "Analyzing Windows Component Store (WinSxS)..." -ForegroundColor Cyan

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "dism.exe"
    $psi.Arguments = "/Online /Cleanup-Image /AnalyzeComponentStore /English"
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $proc.Start() | Out-Null
    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
    $stderrTask = $proc.StandardError.ReadToEndAsync()

    $analyzeSw = [System.Diagnostics.Stopwatch]::StartNew()
    $nextBeatSec = 15
    while (-not $proc.WaitForExit(1000)) {
        if ($analyzeSw.Elapsed.TotalSeconds -ge $nextBeatSec) {
            Write-Host (" -> Still analyzing WinSxS component store ({0:mm\:ss} elapsed)..." -f $analyzeSw.Elapsed) -ForegroundColor Gray
            $nextBeatSec += 15
        }
    }
    $analyzeSw.Stop()

    $stdout = $stdoutTask.GetAwaiter().GetResult()
    $stderr = $stderrTask.GetAwaiter().GetResult()
    $analyzeExit = [int]$proc.ExitCode
    $proc.Dispose()

    if ($analyzeExit -ne 0) {
        $analyzeHex = "0x$($analyzeExit.ToString('X8'))"
        throw "DISM /AnalyzeComponentStore failed with exit code $analyzeExit ($analyzeHex) ($($stderr.Trim()))."
    }

    $info = Parse-DismAnalyzeOutput -OutputText $stdout
    $recLabel = if ($null -eq $info.CleanupRecommended) { "Unknown" } elseif ($info.CleanupRecommended) { "Yes" } else { "No" }
    Write-Log ("WinSxS Analysis: ActualSize={0} | Backups={1} | ReclaimablePackages={2} | CleanupRecommended={3}" -f `
        $info.ActualSize, $info.BackupsSize, $info.ReclaimablePackages, $recLabel) "INFO"
    Write-Host (" -> WinSxS Size: {0} (Backups: {1}, Cleanup Recommended: {2})" -f $info.ActualSize, $info.BackupsSize, $recLabel) -ForegroundColor Gray

    if ($info.CleanupRecommended -eq $false) {
        Write-Log "Component store is already clean; Windows does not recommend cleanup right now." "INFO"
        Write-Host " -> Component store is already clean (no cleanup needed)." -ForegroundColor Green
        return
    }

    $freeBefore = Get-SystemDriveFreeBytes
    Write-Log "Running DISM /Online /Cleanup-Image /StartComponentCleanup..." "INFO"
    Write-Host "Cleaning superseded WinSxS components (DISM /StartComponentCleanup)..." -ForegroundColor Cyan

    $cleanProc = Start-Process -FilePath "dism.exe" -ArgumentList "/Online /Cleanup-Image /StartComponentCleanup /English" -PassThru -Wait -NoNewWindow
    $cleanExit = [int]$cleanProc.ExitCode
    if ($cleanExit -ne 0 -and $cleanExit -ne 3010) {
        throw "DISM /StartComponentCleanup failed with exit code $cleanExit (0x$($cleanExit.ToString('X8')))."
    }
    if ($cleanExit -eq 3010) {
        $Global:RebootReasons += "WinSxS Component Store Cleanup requested a reboot"
    }

    $freeAfter = Get-SystemDriveFreeBytes
    $reclaimed = Format-FreeSpaceDelta -BeforeBytes $freeBefore -AfterBytes $freeAfter
    Write-Log "WinSxS Component Store Cleanup completed (ExitCode: $cleanExit). System drive space reclaimed: $reclaimed" "SUCCESS"
    Write-Host " -> WinSxS cleanup finished. System drive space reclaimed: $reclaimed" -ForegroundColor Green
}
}

# TASK 5B: DISK CLEANUP (CLEANMGR.EXE SYSTEM CACHES)
if ($Plan.DiskCleanup) {
Invoke-MaintenanceTask -TaskName "Disk Cleanup" -EstTime "2-10 Minutes (+20 if Windows Update needs cleaning)." -Action {
    $freeBefore = Get-SystemDriveFreeBytes
    $StateFlag = 1337
    $RegistryPath = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\VolumeCaches"
    $Keys = @(Get-ChildItem -Path $RegistryPath)
    $KeyMap = @{}
    foreach ($k in $Keys) { $KeyMap[$k.PSChildName] = $k.PSPath }

    $CachePlan = Get-VolumeCachePlan `
        -KeyNames @($Keys | Select-Object -ExpandProperty PSChildName) `
        -CleanRecycleBin $Plan.CleanRecycleBin `
        -CleanPreviousWindows $Plan.CleanPreviousWindows

    $EnabledCount = 0
    $ExcludedKeys = @()
    foreach ($entry in $CachePlan) {
        $regKeyPath = $KeyMap[$entry.KeyName]
        New-ItemProperty -Path $regKeyPath -Name "StateFlags$StateFlag" -Value $entry.StateValue -PropertyType DWord -Force | Out-Null
        if ($entry.StateValue -eq 2) {
            $EnabledCount++
        } else {
            $ExcludedKeys += $entry.KeyName
        }
    }

    Write-Log ("Disk Cleanup configured: {0} categories enabled (RecycleBin={1}, PreviousWindows={2}; DownloadsFolder always excluded)." -f $EnabledCount, $Plan.CleanRecycleBin, $Plan.CleanPreviousWindows) "INFO"
    if ($ExcludedKeys.Count -gt 0) {
        Write-Log ("Disk Cleanup explicitly excluded (StateFlags{0}=0): {1}" -f $StateFlag, ($ExcludedKeys -join ", ")) "INFO"
    }
    Write-Host (" -> Running CleanMgr ({0} categories enabled; excluded: {1})..." -f $EnabledCount, $(if ($ExcludedKeys.Count -gt 0) { $ExcludedKeys -join ", " } else { "none" })) -ForegroundColor Cyan

    $cleanTimeoutMin = 30
    $cleanProc = Start-Process -FilePath "cleanmgr.exe" -ArgumentList "/SAGERUN:$StateFlag" -PassThru
    $cleanSw = [System.Diagnostics.Stopwatch]::StartNew()
    $nextHeartbeatSec = 30
    $cleanTimedOut = $false

    try {
        while (-not $cleanProc.WaitForExit(1000)) {
            if ($cleanSw.Elapsed.TotalMinutes -ge $cleanTimeoutMin) {
                $cleanTimedOut = $true
                try { $cleanProc.Kill() } catch {}
                break
            }
            if ($cleanSw.Elapsed.TotalSeconds -ge $nextHeartbeatSec) {
                Write-Host (" -> Disk Cleanup still running ({0}s elapsed)..." -f [int]$cleanSw.Elapsed.TotalSeconds) -ForegroundColor Gray
                $nextHeartbeatSec += 30
            }
        }
    } finally {
        $cleanSw.Stop()
        try { $cleanProc.Dispose() } catch {}
    }

    $freeAfter = Get-SystemDriveFreeBytes
    $reclaimed = Format-FreeSpaceDelta -BeforeBytes $freeBefore -AfterBytes $freeAfter
    if ($cleanTimedOut) {
        Write-Log "CleanMgr timed out after $cleanTimeoutMin minutes and was terminated. System drive space reclaimed so far: $reclaimed" "WARNING"
        Write-Host " -> Warning: Disk Cleanup timed out after $cleanTimeoutMin minutes (terminated). Space reclaimed so far: $reclaimed" -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Warning"
        return
    }

    Write-Log "CleanMgr completed. System drive space reclaimed: $reclaimed" "SUCCESS"
    Write-Host " -> Disk Cleanup finished. System drive space reclaimed: $reclaimed" -ForegroundColor Green
}
}

# TASK 5C: NATIVE TEMP, WINGET CACHE, & DELIVERY OPTIMIZATION SWEEP
if ($Plan.TempCacheSweep) {
Invoke-MaintenanceTask -TaskName "Temp, WinGet & Cache Cleanup" -EstTime "10-30 Seconds" -Action {
    $freeBefore = Get-SystemDriveFreeBytes
    $cutoff24h  = (Get-Date).AddHours(-24)

    $targets = @(
        [PSCustomObject]@{ Label = "User TEMP (>24h)";           Path = $env:TEMP;                                                                                        OlderThan = $cutoff24h; Exclude = @("WinGet") }
        [PSCustomObject]@{ Label = "Windows Temp (>24h)";        Path = (Join-Path -Path $env:SystemRoot -ChildPath "Temp");                                              OlderThan = $cutoff24h; Exclude = @() }
        [PSCustomObject]@{ Label = "User CrashDumps (>24h)";     Path = (Join-Path -Path $env:LOCALAPPDATA -ChildPath "CrashDumps");                                      OlderThan = $cutoff24h; Exclude = @() }
        [PSCustomObject]@{ Label = "User WER Reports (>24h)";    Path = (Join-Path -Path $env:LOCALAPPDATA -ChildPath "Microsoft\Windows\WER");                           OlderThan = $cutoff24h; Exclude = @() }
        [PSCustomObject]@{ Label = "System WER Reports (>24h)";  Path = (Join-Path -Path $env:ProgramData -ChildPath "Microsoft\Windows\WER");                            OlderThan = $cutoff24h; Exclude = @() }
        [PSCustomObject]@{ Label = "WinGet Installer Cache";     Path = (Join-Path -Path $env:LOCALAPPDATA -ChildPath "Temp\WinGet");                                     OlderThan = $null;      Exclude = @() }
        [PSCustomObject]@{ Label = "WinGet Package TempState";   Path = (Join-Path -Path $env:LOCALAPPDATA -ChildPath "Packages\Microsoft.DesktopAppInstaller_8wekyb3d8bbwe\TempState"); OlderThan = $null; Exclude = @() }
    )

    $totalFilesDeleted  = 0
    $totalBytesDeleted  = [int64]0
    $totalLockedSkipped = 0
    $totalReparseSkipped = 0

    Write-Host "Sweeping abandoned temp files (>24h), WinGet installers, Windows Update download cache, and Delivery Optimization cache..." -ForegroundColor Cyan

    foreach ($t in $targets) {
        $res = Invoke-SafeFolderSweep -Path $t.Path -OlderThan $t.OlderThan -ExcludeSubdirNames $t.Exclude
        if (-not $res.Exists) { continue }

        $totalFilesDeleted   += $res.DeletedFiles
        $totalBytesDeleted   += $res.DeletedBytes
        $totalLockedSkipped  += $res.SkippedLocked
        $totalReparseSkipped += $res.SkippedReparse

        $sizeStr = Format-ByteSize -Bytes $res.DeletedBytes
        Write-Log ("  {0}: deleted {1} file(s), {2} dir(s) ({3}); skipped locked={4}, recent={5}, reparse={6}" -f `
            $t.Label, $res.DeletedFiles, $res.DeletedDirs, $sizeStr, $res.SkippedLocked, $res.SkippedRecent, $res.SkippedReparse) "INFO"
        if ($res.DeletedFiles -gt 0 -or $res.DeletedDirs -gt 0) {
            Write-Host ("  - {0}: removed {1} file(s) ({2})" -f $t.Label, $res.DeletedFiles, $sizeStr) -ForegroundColor Gray
        }
    }

    # Guarded Windows Update download staging cache sweep (C:\Windows\SoftwareDistribution\Download)
    $wuDownloadPath = Join-Path -Path $env:SystemRoot -ChildPath "SoftwareDistribution\Download"
    $srvRebootState = Test-IsServicingRebootPending
    $wuTaskEntry    = $Global:Results | Where-Object { $_.Task -eq "Windows Update" } | Select-Object -Last 1
    $wuTaskStatus   = if ($wuTaskEntry) { [string]$wuTaskEntry.Status } else { "" }
    $wuPolicy       = Get-WuDownloadCacheCleanupPolicy `
        -ServicingRebootPending $srvRebootState.Pending `
        -ServicingRebootSummary $srvRebootState.Summary `
        -WindowsUpdateTaskStatus $wuTaskStatus `
        -Cutoff24h $cutoff24h

    if (-not $wuPolicy.AllowCleanup) {
        Write-Log "  Windows Update Download Cache: skipped ($($wuPolicy.Reason))." "INFO"
        Write-Host "  - Windows Update Download Cache: skipped ($($wuPolicy.Reason))." -ForegroundColor Yellow
    } else {
        $wuRes = Invoke-SafeFolderSweep -Path $wuDownloadPath -OlderThan $wuPolicy.OlderThan
        if ($wuRes.Exists) {
            $totalFilesDeleted   += $wuRes.DeletedFiles
            $totalBytesDeleted   += $wuRes.DeletedBytes
            $totalLockedSkipped  += $wuRes.SkippedLocked
            $totalReparseSkipped += $wuRes.SkippedReparse

            $wuSizeStr = Format-ByteSize -Bytes $wuRes.DeletedBytes
            Write-Log ("  {0}: deleted {1} file(s), {2} dir(s) ({3}); skipped locked={4}, recent={5}, reparse={6}" -f `
                $wuPolicy.ModeLabel, $wuRes.DeletedFiles, $wuRes.DeletedDirs, $wuSizeStr, $wuRes.SkippedLocked, $wuRes.SkippedRecent, $wuRes.SkippedReparse) "INFO"
            if ($wuRes.DeletedFiles -gt 0 -or $wuRes.DeletedDirs -gt 0) {
                Write-Host ("  - {0}: removed {1} file(s) ({2})" -f $wuPolicy.ModeLabel, $wuRes.DeletedFiles, $wuSizeStr) -ForegroundColor Gray
            }
        }
    }

    # Purge Windows Delivery Optimization cache immediately
    if (Get-Command Delete-DeliveryOptimizationCache -ErrorAction SilentlyContinue) {
        try {
            Delete-DeliveryOptimizationCache -Force -ErrorAction Stop | Out-Null
            Write-Log "  Delivery Optimization cache purged via Delete-DeliveryOptimizationCache -Force." "INFO"
            Write-Host "  - Delivery Optimization cache purged." -ForegroundColor Gray
        } catch {
            Write-Log "  Delivery Optimization cache purge warning: $($_.Exception.Message)" "WARNING"
        }
    } else {
        Write-Log "  Delete-DeliveryOptimizationCache cmdlet not available on this system." "INFO"
    }

    $freeAfter = Get-SystemDriveFreeBytes
    $driveReclaimed = Format-FreeSpaceDelta -BeforeBytes $freeBefore -AfterBytes $freeAfter
    $sweptStr = Format-ByteSize -Bytes $totalBytesDeleted

    Write-Log "Temp, WinGet & Cache Cleanup finished: removed $totalFilesDeleted file(s) ($sweptStr), skipped $totalLockedSkipped locked / $totalReparseSkipped reparse. System drive delta: $driveReclaimed" "SUCCESS"
    Write-Host " -> Removed $totalFilesDeleted file(s) ($sweptStr). System drive space reclaimed: $driveReclaimed" -ForegroundColor Green
}
}

# TASK 5D: SSD RE-TRIM OPTIMIZATION (INTERNAL SSDS & THIN VHDXS; SKIPS USB & HDDS)
if ($Plan.SsdRetrim) {
Invoke-MaintenanceTask -TaskName "SSD Re-TRIM Optimization" -EstTime "5-15 Seconds" -Action {
    $allInternal = @(Get-InternalFixedVolumes)
    $eligible = @()
    $skippedHdds = @()

    foreach ($v in $allInternal) {
        if ($v.FileSystemType -notin @("NTFS", "ReFS")) { continue }
        if ($v.MediaType -eq "HDD" -and (-not $v.IsVirtualVhdx) -and ($v.ProvisioningType -ne "Thin")) {
            $skippedHdds += "$($v.DriveLetter):"
            continue
        }
        if ($v.MediaType -eq "SSD" -or $v.ProvisioningType -eq "Thin" -or $v.IsVirtualVhdx) {
            $eligible += $v
        }
    }

    if ($skippedHdds.Count -gt 0) {
        Write-Log "Skipped internal mechanical HDD volume(s) during SSD Re-TRIM: $($skippedHdds -join ', ')" "INFO"
    }

    if ($eligible.Count -eq 0) {
        Write-Log "No internal SSD or thin-provisioned VHDX volumes detected. Skipping SSD Re-TRIM." "INFO"
        Write-Host " -> Skipped: No internal SSD or thin VHDX volumes detected." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Skipped"
        return
    }

    Write-Host "Running Re-TRIM across $($eligible.Count) internal SSD/thin VHDX drive(s)..." -ForegroundColor Cyan
    $trimmedCount = 0
    $failedDrives = @()

    foreach ($v in $eligible) {
        $dl = $v.DriveLetter
        $kindTag = if ($v.IsVirtualVhdx) { "Virtual/Thin VHDX" } else { "$($v.BusType) SSD" }
        $volDesc = if ($v.Label) { "$($v.Label) | $kindTag" } else { $kindTag }
        Write-Log "  Re-TRIMming ${dl}: ($volDesc)..." "INFO"

        try {
            Optimize-Volume -DriveLetter $dl -ReTrim -ErrorAction Stop
            $trimmedCount++
            Write-Log "  Re-TRIM completed on ${dl}: via Optimize-Volume." "SUCCESS"
            Write-Host "  - ${dl}: ($kindTag) Re-TRIM completed." -ForegroundColor Green
        } catch {
            Write-Log "  Optimize-Volume -ReTrim failed on ${dl}: ($($_.Exception.Message)); trying defrag.exe ${dl}: /L fallback..." "WARNING"
            $dfProc = Start-Process -FilePath "defrag.exe" -ArgumentList "${dl}: /L" -NoNewWindow -Wait -PassThru
            if ($dfProc.ExitCode -eq 0) {
                $trimmedCount++
                Write-Log "  Re-TRIM completed on ${dl}: via defrag.exe /L." "SUCCESS"
                Write-Host "  - ${dl}: ($kindTag) Re-TRIM completed (defrag /L)." -ForegroundColor Green
            } else {
                $failedDrives += "${dl}:"
                Write-Log "  Re-TRIM failed on ${dl}: (defrag.exe exit code $($dfProc.ExitCode))." "WARNING"
                Write-Host "  - Warning: Re-TRIM failed on ${dl}: (code $($dfProc.ExitCode))." -ForegroundColor Yellow
            }
        }
    }

    if ($failedDrives.Count -gt 0 -and $trimmedCount -eq 0) {
        throw "SSD Re-TRIM failed on all eligible drive(s): $($failedDrives -join ', ')."
    }
    if ($failedDrives.Count -gt 0) {
        $Global:CurrentTaskStatus = "Warning"
        Write-Host " -> Re-TRIM completed on $trimmedCount/$($eligible.Count) drive(s); failed: $($failedDrives -join ', ')." -ForegroundColor Yellow
    } else {
        Write-Host " -> Re-TRIM completed on all $trimmedCount internal SSD/VHDX drive(s)." -ForegroundColor Green
    }
}
}

# ===========================================================================
# GROUP 3: SYSTEM HEALTH (ONLINE NTFS SCAN + DISM + SFC)
# ===========================================================================

# TASK 6A: ONLINE NTFS FILESYSTEM SCAN (ZERO-REBOOT; DEFERRED REPAIR IN PHASE 4)
if ($Plan.NtfsScan) {
Invoke-MaintenanceTask -TaskName "Online NTFS Filesystem Scan" -EstTime "15-60 Seconds" -Action {
    $ntfsVolumes = @(Get-InternalFixedVolumes |
        Where-Object { $_.FileSystemType -eq "NTFS" } |
        Sort-Object @{ Expression = { $_.IsSystemDrive }; Descending = $true }, @{ Expression = { $_.DriveLetter }; Ascending = $true })

    if ($ntfsVolumes.Count -eq 0) {
        Write-Log "No internal fixed NTFS volumes found. Skipping Online NTFS Scan." "WARNING"
        Write-Host " -> Skipped: No internal fixed NTFS volumes detected." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Skipped"
        return
    }

    Write-Host "Scanning $($ntfsVolumes.Count) internal fixed NTFS volume(s) online (zero reboot)..." -ForegroundColor Cyan

    $cleanStatuses      = @("NoErrorsFound", "ScanNoErrorsFound")
    $fixedOnlineStatuses = @("ErrorsFixed", "MinorErrorsFixedOrCleanup", "ScanErrorsFoundAndFixedOnline", "ScanFoundAndFixedLeaks")
    $needsRepairStatuses = @("ScanErrorsFixedOnlineAlsoNeedSpotFix", "ScanErrorsFoundNeedSpotFix", "NeedOfflineScanAndFix", "ScanFoundLeaks")

    $issuesFound = 0
    foreach ($v in $ntfsVolumes) {
        $dl = $v.DriveLetter
        $lblPart = if ($v.Label) { " ($($v.Label))" } else { "" }
        Write-Log "  Scanning ${dl}:${lblPart} via Repair-Volume -Scan..." "INFO"
        try {
            $statusObj = Repair-Volume -DriveLetter $dl -Scan -ErrorAction Stop
            $statusStr = "$statusObj".Trim()
        } catch {
            $issuesFound++
            Write-Log "  Repair-Volume -Scan failed on ${dl}: $($_.Exception.Message)" "WARNING"
            Write-Host "  - Warning: Could not scan ${dl}: ($($_.Exception.Message))" -ForegroundColor Yellow
            $Global:CurrentTaskStatus = "Warning"
            continue
        }

        if ($cleanStatuses -contains $statusStr) {
            Write-Log "  ${dl}: NTFS scan clean ($statusStr)." "SUCCESS"
            Write-Host "  - ${dl}: Healthy ($statusStr)." -ForegroundColor Green
        } elseif ($fixedOnlineStatuses -contains $statusStr) {
            Write-Log "  ${dl}: NTFS minor errors found and fixed online ($statusStr)." "SUCCESS"
            Write-Host "  - ${dl}: Minor errors found and fixed online ($statusStr)." -ForegroundColor Green
        } elseif ($needsRepairStatuses -contains $statusStr) {
            $issuesFound++
            $Global:NtfsRepairQueue += [PSCustomObject]@{
                DriveLetter   = $dl
                Label         = $v.Label
                Status        = $statusStr
                IsSystemDrive = $v.IsSystemDrive
            }
            Write-Log "  ${dl}: NTFS corruption detected ($statusStr). Deferred to Phase 4 post-run repair menu." "WARNING"
            Write-Host "  - Warning: ${dl}: requires SpotFix/offline repair ($statusStr). Repair will be offered after summary." -ForegroundColor Yellow
            $Global:CurrentTaskStatus = "Warning"
        } else {
            $issuesFound++
            Write-Log "  ${dl}: NTFS scan returned status '$statusStr'." "WARNING"
            Write-Host "  - Warning: ${dl}: returned '$statusStr'." -ForegroundColor Yellow
            $Global:CurrentTaskStatus = "Warning"
        }
    }

    if ($issuesFound -eq 0) {
        Write-Host " -> All $($ntfsVolumes.Count) internal NTFS volume(s) verified healthy." -ForegroundColor Green
    }
}
}
if ($Plan.DismCheck) {
Invoke-MaintenanceTask -TaskName "DISM Image Check" -EstTime "5-15 Minutes" -Action {
    $srvReboot = Test-IsServicingRebootPending
    if ($srvReboot.Pending) {
        $Global:RebootReasons += "Pending Windows servicing reboot must complete before DISM Image Check"
        Write-Log "Deferred DISM Image Check because a Windows servicing reboot is pending ($($srvReboot.Summary)). Reboot first, then re-run." "WARNING"
        Write-Host " -> Deferred: A Windows servicing reboot is pending. Reboot first, then re-run DISM Image Check." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Warning"
        return
    }

    Write-Log "Running DISM ScanHealth..." "INFO"
    Write-Host "Running DISM ScanHealth (repair will be offered after the summary if issues are found)..." -ForegroundColor Cyan

    $Scan = Start-Process -FilePath "dism.exe" -ArgumentList "/Online /Cleanup-Image /ScanHealth" -PassThru -Wait -NoNewWindow
    $ScanExit = [int]$Scan.ExitCode
    $ScanExitHex = "0x$($ScanExit.ToString('X8'))"
    Write-Log "DISM ScanHealth exited with code $ScanExit ($ScanExitHex)." "INFO"

    # Query component store health state via native dism.exe /CheckHealth /English
    # (avoids PowerShell Dism module 'Class not registered' failures on ARM64 pwsh 7)
    $HealthState = "Unknown"
    try {
        $CheckResult = Get-DismHealthState
        $HealthState = $CheckResult.State
        Write-Log "DISM CheckHealth (native /English): State=$HealthState, ExitCode=$($CheckResult.ExitCode)" "INFO"
    } catch {
        Write-Log "Warning: Could not query native DISM CheckHealth: $($_.Exception.Message)" "WARNING"
    }

    if ($HealthState -eq "Healthy" -and $ScanExit -eq 0) {
        $Global:DismHealthState = "Healthy"
        Write-Log "DISM ScanHealth Passed. Component store is Healthy." "SUCCESS"
        Write-Host " -> Component store is Healthy. No repair needed." -ForegroundColor Green
        return
    }

    if ($HealthState -in @("Repairable", "NonRepairable")) {
        $Global:DismHealthState = $HealthState
        Write-Log "DISM detected component store corruption (ImageHealthState: $HealthState). Deferred to post-run maintenance menu." "WARNING"
        Write-Host " -> Warning: Component store state is '$HealthState'. Repair options will be offered after the summary report." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Warning"
        return
    }

    if ($ScanExit -ne 0) {
        $Global:DismHealthState = "Unknown"
        throw "DISM ScanHealth failed with exit code $ScanExit ($ScanExitHex)."
    }

    Write-Log "DISM ScanHealth exited with code 0, but ImageHealthState could not be confirmed." "WARNING"
    Write-Host " -> Warning: DISM ScanHealth completed (code 0), but ImageHealthState could not be confirmed." -ForegroundColor Yellow
    $Global:CurrentTaskStatus = "Warning"
}
}

if ($Plan.SfcScan) {
Invoke-MaintenanceTask -TaskName "System File Checker" -EstTime "10-30 Minutes" -Action {
    if ($Global:DismHealthState -in @("Repairable", "NonRepairable")) {
        $deferMsg = "Deferred SFC /scannow because DISM reported component store state '$($Global:DismHealthState)'. Repair the component store in the post-run menu first; SFC will be offered automatically right after."
        Write-Log "SFC: $deferMsg" "WARNING"
        Write-Host " -> Deferred: DISM reported component store state '$($Global:DismHealthState)'. Repair the component store in the post-run menu first; SFC will be offered right after." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Warning"
        return
    }
    Invoke-SfcWithCbsAnalysis -Label "SFC /scannow"
}
}

# ===========================================================================
# PHASE 3: WINDETOX FINAL SUMMARY REPORT (CONSOLE + LOG FILE)
# ===========================================================================
if ($WakeLockActive) {
    Disable-UnattendedWakeLock
    $WakeLockActive = $false
    Write-Log "System sleep prevention released." "INFO"
}
Set-ConsoleWindowTitle -Title "WinDetox: Summary Report"
Write-Host "`n"
Write-Host "==========================================================" -ForegroundColor White
Write-Host "            WinDetox MAINTENANCE SUMMARY REPORT" -ForegroundColor White
Write-Host "==========================================================" -ForegroundColor White

$SummaryHeader = "{0,-34} {1,-10} {2,-10}" -f "TASK NAME", "STATUS", "DURATION"
$SummaryDivider = "-------------------------------------------------------"
Write-Host $SummaryHeader -ForegroundColor Gray
Write-Host $SummaryDivider -ForegroundColor Gray

Write-Log "========== MAINTENANCE SUMMARY REPORT ==========" "INFO"
Write-Log $SummaryHeader "INFO"
Write-Log $SummaryDivider "INFO"

foreach ($res in $Global:Results) {
    $Color = switch ($res.Status) {
        "Success" { "Green" }
        "Skipped" { "Yellow" }
        "Warning" { "Yellow" }
        default   { "Red" }
    }
    $SummaryLine = "{0,-34} {1,-10} {2,-10}" -f $res.Task, $res.Status, $res.Duration
    Write-Host $SummaryLine -ForegroundColor $Color
    Write-Log $SummaryLine "INFO"
}

Write-Host "`nLog file saved to: $LogFile" -ForegroundColor Cyan

# ===========================================================================
# PHASE 4: POST-RUN ADDITIONAL MAINTENANCE
# ===========================================================================

# 4A. Interactive NTFS Filesystem Repair Menu
if ($Global:NtfsRepairQueue.Count -gt 0) {
    Write-Host "`n==========================================" -ForegroundColor Yellow
    Write-Host "   ADDITIONAL MAINTENANCE: NTFS REPAIR" -ForegroundColor Yellow
    Write-Host "==========================================" -ForegroundColor Yellow

    foreach ($vol in $Global:NtfsRepairQueue) {
        $dl = $vol.DriveLetter
        $labelSuffix = if ($vol.Label) { " ($($vol.Label))" } else { "" }
        Write-Host "Volume ${dl}:${labelSuffix} reported NTFS state: $($vol.Status)" -ForegroundColor Yellow

        if ($vol.IsSystemDrive) {
            $ntfsOpts = @(
                [PSCustomObject]@{ Key = "ScheduleSpotFix"; Label = "Schedule fast boot-time NTFS SpotFix on ${dl}: (chkdsk ${dl}: /spotfix)"; Description = "Runs a quick targeted NTFS repair during the next Windows startup." }
                [PSCustomObject]@{ Key = "Skip";            Label = "Skip NTFS repair for ${dl}:";                                            Description = "Leave volume unchanged for now." }
            )
            $ntfsChoice = Show-ChoiceMenu -Title "Repair system drive ${dl}: at next boot?" -Subtitle "System drive ${dl}: cannot dismount while Windows is running." -Options $ntfsOpts -InitialIndex 0
            if ($ntfsChoice -eq "ScheduleSpotFix") {
                Invoke-MaintenanceTask -TaskName "Schedule NTFS SpotFix (${dl}:)" -EstTime "5 Seconds" -Action {
                    Write-Log "User selected scheduling boot-time chkdsk ${dl}: /spotfix." "INFO"
                    $chkProc = Start-Process -FilePath "cmd.exe" -ArgumentList "/c `"echo Y|chkdsk.exe ${dl}: /spotfix`"" -NoNewWindow -Wait -PassThru
                    Write-Log "chkdsk ${dl}: /spotfix scheduling exited with code $($chkProc.ExitCode)." "INFO"
                    $Global:RebootReasons += "Scheduled boot-time NTFS SpotFix on ${dl}:"
                    Write-Host " -> Boot-time NTFS SpotFix scheduled for ${dl}: on next restart." -ForegroundColor Green
                }
            } else {
                Write-Log "User skipped post-run NTFS SpotFix scheduling for ${dl}:." "INFO"
            }
        } else {
            $ntfsOpts = @(
                [PSCustomObject]@{ Key = "RunSpotFix"; Label = "Run NTFS SpotFix now on ${dl}: (Repair-Volume -SpotFix)"; Description = "Briefly dismounts ${dl}: to apply targeted NTFS repair right now." }
                [PSCustomObject]@{ Key = "Skip";       Label = "Skip NTFS repair for ${dl}:";                             Description = "Leave volume unchanged for now." }
            )
            $ntfsChoice = Show-ChoiceMenu -Title "Repair NTFS errors on volume ${dl}:${labelSuffix} now?" -Options $ntfsOpts -InitialIndex 0
            if ($ntfsChoice -eq "RunSpotFix") {
                Invoke-MaintenanceTask -TaskName "NTFS SpotFix (${dl}:)" -EstTime "10-60 Seconds" -Action {
                    Write-Log "User selected live Repair-Volume -DriveLetter $dl -SpotFix." "INFO"
                    $fixResult = Repair-Volume -DriveLetter $dl -SpotFix -ErrorAction Stop
                    Write-Log "Repair-Volume -SpotFix on ${dl}: returned '$fixResult'." "SUCCESS"
                    Write-Host " -> NTFS SpotFix on ${dl}: finished ($fixResult)." -ForegroundColor Green
                }
            } else {
                Write-Log "User skipped post-run NTFS SpotFix on ${dl}:." "INFO"
            }
        }
    }
}

# 4B. Interactive DISM Image Repair Menu
if ($Global:DismHealthState -in @("Repairable", "NonRepairable")) {
    Write-Host "`n==========================================" -ForegroundColor Yellow
    Write-Host "   ADDITIONAL MAINTENANCE: DISM REPAIR" -ForegroundColor Yellow
    Write-Host "==========================================" -ForegroundColor Yellow
    Write-Host "DISM reported the Windows component store state as: $($Global:DismHealthState)" -ForegroundColor Yellow

    $wuBlockReason = Get-WindowsUpdateBlockReason
    if ($wuBlockReason) {
        Write-Host "Notice: $wuBlockReason" -ForegroundColor Yellow
        Write-Host "Online repair via Windows Update may fail with 0x800f081f unless updates are unpaused or a local source is used." -ForegroundColor Gray
        Write-Log "Post-run DISM notice: $wuBlockReason" "WARNING"
    }

    $cpuArch = $env:PROCESSOR_ARCHITECTURE
    $RepairOptions = @(
        [PSCustomObject]@{ Key = "OnlineWU";    Label = "Repair online via Windows Update (/RestoreHealth)";                  Description = "Downloads healthy component files from Windows Update (standard method)." }
        [PSCustomObject]@{ Key = "LocalSource"; Label = "Repair from local Windows 11 source (ISO / WIM / ESD / folder)";     Description = "Uses /Source:<path> /LimitAccess. Match architecture ($cpuArch)." }
        [PSCustomObject]@{ Key = "CleanupThen"; Label = "Component Store Cleanup + Online Repair";                            Description = "Runs /StartComponentCleanup first, then /RestoreHealth via Windows Update." }
        [PSCustomObject]@{ Key = "Skip";        Label = "Skip repair for now";                                                Description = "Leave image unchanged and continue." }
    )

    $RepairChoice = Show-ChoiceMenu -Title "Would you like to repair the Windows image now?" -Subtitle "Choose a repair method:" -Options $RepairOptions -InitialIndex 0

    $RepairRan = $false
    $RepairSucceeded = $false

    switch ($RepairChoice) {
        "OnlineWU" {
            $RepairRan = $true
            Invoke-MaintenanceTask -TaskName "DISM RestoreHealth (Online)" -EstTime "5-20 Minutes" -Action {
                Write-Log "User selected post-run DISM RestoreHealth (Online via Windows Update)." "INFO"
                $Restore = Start-Process -FilePath "dism.exe" -ArgumentList "/Online /Cleanup-Image /RestoreHealth" -PassThru -Wait -NoNewWindow
                if ($Restore.ExitCode -ne 0) {
                    throw "DISM RestoreHealth (Online) failed with exit code $($Restore.ExitCode) (0x$(([int]$Restore.ExitCode).ToString('X8')))."
                }
                Write-Log "DISM RestoreHealth (Online) completed with exit code 0." "SUCCESS"
            }
            if (($Global:Results[-1]).Status -eq "Success") { $RepairSucceeded = $true }
        }
        "LocalSource" {
            Write-Host "Provide a mounted Windows 11 ISO drive (e.g. D:), a .wim/.esd file, or an offline Windows folder (match $cpuArch)." -ForegroundColor Cyan
            $rawSrc = Read-Host "Source path (leave blank to cancel)"
            if (-not [string]::IsNullOrWhiteSpace($rawSrc)) {
                $resolved = Resolve-DismSourceTarget -RawInput $rawSrc
                $finalSourceSpec = $null

                if ($resolved.Kind -eq "Invalid") {
                    Write-Log "Invalid local DISM repair source: $($resolved.Message)" "WARNING"
                    Write-Host " -> $($resolved.Message) Skipping repair." -ForegroundColor Yellow
                } elseif ($resolved.Kind -eq "ReadySpec") {
                    $finalSourceSpec = $resolved.SourceSpec
                } elseif ($resolved.Kind -eq "ImageFile") {
                    try {
                        $images = @(Get-DismWimImages -ImagePath $resolved.FilePath)
                        if ($images.Count -eq 1) {
                            $chosenIdx = $images[0].ImageIndex
                            $finalSourceSpec = "{0}:{1}:{2}" -f $resolved.ImageType, $resolved.FilePath, $chosenIdx
                        } elseif ($images.Count -gt 1) {
                            $imgOpts = @()
                            $defaultIdx = 0
                            for ($k = 0; $k -lt $images.Count; $k++) {
                                $img = $images[$k]
                                $sizeDesc = if ($img.ImageSize) { "Size: $($img.ImageSize)" } else { "" }
                                $imgOpts += [PSCustomObject]@{
                                    Key         = "$($img.ImageIndex)"
                                    Label       = "Index $($img.ImageIndex): $($img.ImageName)"
                                    Description = $sizeDesc
                                }
                                if ($img.ImageName -match 'Pro$' -or $img.ImageName -match 'Windows 11 Pro') {
                                    $defaultIdx = $k
                                }
                            }
                            $pickedIdx = Show-ChoiceMenu -Title "Select Windows Edition Index ($($resolved.FilePath))" -Options $imgOpts -InitialIndex $defaultIdx
                            if ($pickedIdx) {
                                $finalSourceSpec = "{0}:{1}:{2}" -f $resolved.ImageType, $resolved.FilePath, $pickedIdx
                            }
                        }
                    } catch {
                        Write-Log "Failed to inspect image file '$($resolved.FilePath)': $($_.Exception.Message)" "ERROR"
                        Write-Host " -> Failed to inspect image file: $($_.Exception.Message)" -ForegroundColor Red
                    }
                }

                if ($finalSourceSpec) {
                    $RepairRan = $true
                    Invoke-MaintenanceTask -TaskName "DISM RestoreHealth (Local)" -EstTime "5-20 Minutes" -Action {
                        Write-Log "User selected post-run DISM RestoreHealth using local source: $finalSourceSpec" "INFO"
                        $argStr = "/Online /Cleanup-Image /RestoreHealth /Source:`"$finalSourceSpec`" /LimitAccess"
                        $Restore = Start-Process -FilePath "dism.exe" -ArgumentList $argStr -PassThru -Wait -NoNewWindow
                        if ($Restore.ExitCode -ne 0) {
                            throw "DISM RestoreHealth (Local) failed with exit code $($Restore.ExitCode) (0x$(([int]$Restore.ExitCode).ToString('X8')))."
                        }
                        Write-Log "DISM RestoreHealth (Local) completed with exit code 0." "SUCCESS"
                    }
                    if (($Global:Results[-1]).Status -eq "Success") { $RepairSucceeded = $true }
                } else {
                    Write-Log "User cancelled local DISM repair source selection." "INFO"
                }
            } else {
                Write-Log "User cancelled local DISM repair." "INFO"
            }
        }
        "CleanupThen" {
            $RepairRan = $true
            Invoke-MaintenanceTask -TaskName "DISM Cleanup + RestoreHealth" -EstTime "10-25 Minutes" -Action {
                Write-Log "User selected post-run DISM StartComponentCleanup + RestoreHealth." "INFO"
                Write-Host "Step 1/2: Running DISM /StartComponentCleanup..." -ForegroundColor Cyan
                $Clean = Start-Process -FilePath "dism.exe" -ArgumentList "/Online /Cleanup-Image /StartComponentCleanup" -PassThru -Wait -NoNewWindow
                if ($Clean.ExitCode -ne 0) {
                    $cleanHex = "0x$(([int]$Clean.ExitCode).ToString('X8'))"
                    Write-Log "DISM StartComponentCleanup exited with code $($Clean.ExitCode) ($cleanHex); continuing to RestoreHealth." "WARNING"
                }
                Write-Host "Step 2/2: Running DISM /RestoreHealth..." -ForegroundColor Cyan
                $Restore = Start-Process -FilePath "dism.exe" -ArgumentList "/Online /Cleanup-Image /RestoreHealth" -PassThru -Wait -NoNewWindow
                if ($Restore.ExitCode -ne 0) {
                    throw "DISM RestoreHealth failed with exit code $($Restore.ExitCode) (0x$(([int]$Restore.ExitCode).ToString('X8')))."
                }
                Write-Log "DISM Cleanup + RestoreHealth completed with exit code 0." "SUCCESS"
            }
            if (($Global:Results[-1]).Status -eq "Success") { $RepairSucceeded = $true }
        }
        default {
            Write-Log "User skipped post-run DISM image repair." "INFO"
            Write-Host " -> Skipped DISM image repair." -ForegroundColor Yellow
        }
    }

    if ($RepairRan) {
        $Global:RebootReasons += "DISM image repair was performed"
        try {
            $PostCheck = Get-DismHealthState
            $PostState = $PostCheck.State
            $Global:DismHealthState = $PostState
            Write-Log "Post-repair DISM CheckHealth (native /English): State=$PostState, ExitCode=$($PostCheck.ExitCode)" "INFO"
            $stateColor = if ($PostState -eq "Healthy") { "Green" } else { "Yellow" }
            Write-Host " -> Post-repair component store state: $PostState" -ForegroundColor $stateColor
        } catch {
            Write-Log "Could not re-check DISM health after repair: $($_.Exception.Message)" "WARNING"
        }

        if ($RepairSucceeded) {
            $postRepairReboot = Test-IsServicingRebootPending
            if ($postRepairReboot.Pending) {
                Write-Log "Skipping immediate post-repair SFC prompt because a servicing reboot is pending ($($postRepairReboot.Summary))." "INFO"
                Write-Host " -> Notice: Windows requires a restart to finalize servicing changes before SFC /scannow can run." -ForegroundColor Yellow
            } else {
                $sfcFollowUp = Show-ChoiceMenu -Title "DISM repair succeeded. Run System File Checker (SFC /scannow) now?" -Options @(
                    [PSCustomObject]@{ Key = "RunSfc";  Label = "Yes - Run SFC /scannow now"; Description = "Verifies and repairs system files against the repaired component store." }
                    [PSCustomObject]@{ Key = "SkipSfc"; Label = "No - Skip SFC for now";      Description = "Proceed to finish." }
                ) -InitialIndex 0

                if ($sfcFollowUp -eq "RunSfc") {
                    Invoke-MaintenanceTask -TaskName "Post-Repair SFC Scan" -EstTime "10-20 Minutes" -Action {
                        Invoke-SfcWithCbsAnalysis -Label "Post-repair SFC /scannow"
                    }
                }
            }
        }
    }
}

# 4C. Post-Run Reboot Prompt
$RebootStatus = Get-PendingRebootStatus
if ($RebootStatus.Needed) {
    Write-Host "`n==========================================" -ForegroundColor Yellow
    Write-Host "   REBOOT RECOMMENDED" -ForegroundColor Yellow
    Write-Host "==========================================" -ForegroundColor Yellow
    foreach ($reason in $RebootStatus.Reasons) {
        Write-Host " - $reason" -ForegroundColor Yellow
    }
    Write-Log ("Reboot recommended: {0}" -f ($RebootStatus.Reasons -join "; ")) "INFO"

    $RebootChoice = Show-ChoiceMenu -Title "How would you like to finish?" -Options @(
        [PSCustomObject]@{ Key = "Exit";   Label = "Exit without rebooting (Recommended)"; Description = "Lets you save open work and reboot manually later." }
        [PSCustomObject]@{ Key = "Reboot"; Label = "Reboot computer now";                  Description = "Runs Restart-Computer immediately." }
    ) -InitialIndex 0

    $loggedChoice = if ($RebootChoice) { $RebootChoice } else { "Cancelled/Esc" }
    Write-Log "Post-run reboot menu choice: $loggedChoice" "INFO"

    if ($RebootChoice -eq "Reboot") {
        Write-Host "Rebooting now..." -ForegroundColor Magenta
        Restart-Computer
        exit 0
    }
    exit 0
}

Clear-ConsoleInputBuffer
Read-Host -Prompt "Press Enter to close"
}
catch {
    $errMsg = $_.Exception.Message
    $errLine = $_.InvocationInfo.ScriptLineNumber
    Write-Log "Unhandled fatal error at line ${errLine}: $errMsg" "FATAL"
    Write-Host "`n==========================================" -ForegroundColor Red
    Write-Host "   UNEXPECTED SCRIPT ERROR (Line $errLine)" -ForegroundColor Red
    Write-Host "==========================================" -ForegroundColor Red
    Write-Host $errMsg -ForegroundColor Red
    Write-Host "`nLog file saved to: $LogFile" -ForegroundColor Cyan
    Clear-ConsoleInputBuffer
    Read-Host -Prompt "Press Enter to close"
}
finally {
    if ($WakeLockActive) {
        Disable-UnattendedWakeLock
        $WakeLockActive = $false
    }
    Restore-ConsoleQuickEdit -State $QuickEditState
    Exit-SingleInstanceLock -LockState $InstanceLock
}