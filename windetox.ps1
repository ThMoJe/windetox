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
$Global:WmiRepoInconsistent = $false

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

$script:WinDetoxUtf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Write-Log {
    param ([string]$Message, [string]$Type = "INFO")
    $TimeStamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $SingleLineMsg = if ($null -ne $Message) { ($Message -replace "(\r?\n)+", " | ").TrimEnd() } else { "" }
    $LogEntry = "[$TimeStamp] [$Type] $SingleLineMsg"
    try {
        $enc = if ($script:WinDetoxUtf8NoBom) { $script:WinDetoxUtf8NoBom } else { New-Object System.Text.UTF8Encoding($false) }
        [System.IO.File]::AppendAllText($LogFile, ($LogEntry + [Environment]::NewLine), $enc)
    } catch {}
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

    # Hold a scoped wake lock for Phase 4 post-run repairs when Phase 2's continuous wake lock is already released
    $taskWakeLockAcquired = $false
    if ((-not $script:WakeLockActive) -and (Get-Command Enable-UnattendedWakeLock -ErrorAction SilentlyContinue)) {
        $taskWakeLockAcquired = Enable-UnattendedWakeLock
    }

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
    finally {
        if ($taskWakeLockAcquired -and (Get-Command Disable-UnattendedWakeLock -ErrorAction SilentlyContinue)) {
            Disable-UnattendedWakeLock
        }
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
        if ($registeredTask) {
            try {
                if ([int]$registeredTask.State -eq 4) { $registeredTask.Stop(0) }
            } catch {}
        }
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
        try { if (-not $proc.HasExited) { $proc.Kill() } } catch {}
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

function New-MaintenanceMenuRows {
    # 32 total rows across 4 groups; sub-toggles and GROUP: Advanced start collapsed so only 22 rows render at startup (fitting a standard 30-row terminal):
    return @(
        [PSCustomObject]@{ Kind = "Group";     Key = "Updates";              Group = "Updates";      Parent = $null;           Collapsible = $true;  Expanded = $true;  DefaultExpanded = $true;  Checked = $true;  Default = $true;  Label = "GROUP: Updates" }
        [PSCustomObject]@{ Kind = "Task";      Key = "SystemRestorePoint";   Group = "Updates";      Parent = $null;           Collapsible = $false; Expanded = $false; DefaultExpanded = $false; Checked = $true;  Default = $true;  Label = "Pre-Run System Restore Point (24h throttle; skips if protection off)" }
        [PSCustomObject]@{ Kind = "Task";      Key = "TimeSyncUptime";       Group = "Updates";      Parent = $null;           Collapsible = $false; Expanded = $false; DefaultExpanded = $false; Checked = $true;  Default = $true;  Label = "Windows Time Sync & Uptime Check (w32tm resync + Fast Startup check)" }
        [PSCustomObject]@{ Kind = "Task";      Key = "WindowsUpdate";        Group = "Updates";      Parent = $null;           Collapsible = $true;  Expanded = $false; DefaultExpanded = $false; Checked = $true;  Default = $true;  Label = "Windows Update (& Other Microsoft Products)" }
        [PSCustomObject]@{ Kind = "SubToggle"; Key = "WuDrivers";            Group = "Updates";      Parent = "WindowsUpdate"; Collapsible = $false; Expanded = $false; DefaultExpanded = $false; Checked = $true;  Default = $true;  Label = "Drivers & BIOS/UEFI Firmware (automatic/recommended)" }
        [PSCustomObject]@{ Kind = "SubToggle"; Key = "WuLatestPreview";      Group = "Updates";      Parent = "WindowsUpdate"; Collapsible = $false; Expanded = $false; DefaultExpanded = $false; Checked = $true;  Default = $true;  Label = "Get latest & preview updates (opt-in + UsoClient scan)" }
        [PSCustomObject]@{ Kind = "Task";      Key = "DefenderUpdates";      Group = "Updates";      Parent = $null;           Collapsible = $false; Expanded = $false; DefaultExpanded = $false; Checked = $true;  Default = $true;  Label = "Microsoft Defender Definitions" }
        [PSCustomObject]@{ Kind = "Task";      Key = "StoreUpdates";         Group = "Updates";      Parent = $null;           Collapsible = $false; Expanded = $false; DefaultExpanded = $false; Checked = $true;  Default = $true;  Label = "Microsoft Store Updates" }
        [PSCustomObject]@{ Kind = "Task";      Key = "OfficeUpdates";        Group = "Updates";      Parent = $null;           Collapsible = $false; Expanded = $false; DefaultExpanded = $false; Checked = $true;  Default = $true;  Label = "Office 365 Updates" }
        [PSCustomObject]@{ Kind = "Task";      Key = "WingetUpdates";        Group = "Updates";      Parent = $null;           Collapsible = $true;  Expanded = $false; DefaultExpanded = $false; Checked = $true;  Default = $true;  Label = "3rd Party App Updates (Winget)" }
        [PSCustomObject]@{ Kind = "SubToggle"; Key = "WingetMachine";        Group = "Updates";      Parent = "WingetUpdates"; Collapsible = $false; Expanded = $false; DefaultExpanded = $false; Checked = $true;  Default = $true;  Label = "Machine-scope apps (Admin: --scope machine)" }
        [PSCustomObject]@{ Kind = "SubToggle"; Key = "WingetUser";           Group = "Updates";      Parent = "WingetUpdates"; Collapsible = $false; Expanded = $false; DefaultExpanded = $false; Checked = $true;  Default = $true;  Label = "User-scope & portable apps (User: --scope user)" }

        [PSCustomObject]@{ Kind = "Group";     Key = "DiskStorage";          Group = "DiskStorage";  Parent = $null;           Collapsible = $true;  Expanded = $true;  DefaultExpanded = $true;  Checked = $true;  Default = $true;  Label = "GROUP: Disk & Storage" }
        [PSCustomObject]@{ Kind = "Task";      Key = "DiskCleanup";          Group = "DiskStorage";  Parent = $null;           Collapsible = $true;  Expanded = $false; DefaultExpanded = $false; Checked = $true;  Default = $true;  Label = "Disk Cleanup (cleanmgr.exe - Windows system caches)" }
        [PSCustomObject]@{ Kind = "SubToggle"; Key = "CleanRecycleBin";      Group = "DiskStorage";  Parent = "DiskCleanup";   Collapsible = $false; Expanded = $false; DefaultExpanded = $false; Checked = $true;  Default = $true;  Label = "Empty Recycle Bin" }
        [PSCustomObject]@{ Kind = "SubToggle"; Key = "CleanPreviousWindows"; Group = "DiskStorage";  Parent = "DiskCleanup";   Collapsible = $false; Expanded = $false; DefaultExpanded = $false; Checked = $true;  Default = $true;  Label = "Remove Previous Windows Installations (Windows.old)" }
        [PSCustomObject]@{ Kind = "Task";      Key = "TempCacheSweep";       Group = "DiskStorage";  Parent = $null;           Collapsible = $false; Expanded = $false; DefaultExpanded = $false; Checked = $true;  Default = $true;  Label = "Temp, WinGet & Cache Cleanup (all profiles 24h temp + WU/DO cache)" }
        [PSCustomObject]@{ Kind = "Task";      Key = "SpoolerBitsCleanup";   Group = "DiskStorage";  Parent = $null;           Collapsible = $false; Expanded = $false; DefaultExpanded = $false; Checked = $true;  Default = $true;  Label = "Stale Print Spooler & BITS Queue Cleanup (>24h stuck jobs)" }
        [PSCustomObject]@{ Kind = "Task";      Key = "SsdRetrim";            Group = "DiskStorage";  Parent = $null;           Collapsible = $false; Expanded = $false; DefaultExpanded = $false; Checked = $true;  Default = $true;  Label = "SSD Re-TRIM Optimization (internal SSDs & thin VHDXs)" }

        [PSCustomObject]@{ Kind = "Group";     Key = "SystemHealth";         Group = "SystemHealth"; Parent = $null;           Collapsible = $true;  Expanded = $true;  DefaultExpanded = $true;  Checked = $true;  Default = $true;  Label = "GROUP: System Health" }
        [PSCustomObject]@{ Kind = "Task";      Key = "DriveSmartCheck";      Group = "SystemHealth"; Parent = $null;           Collapsible = $false; Expanded = $false; DefaultExpanded = $false; Checked = $true;  Default = $true;  Label = "Physical Drive SMART, Wear & Temp Check (internal SSDs/HDDs)" }
        [PSCustomObject]@{ Kind = "Task";      Key = "DeviceManagerCheck";   Group = "SystemHealth"; Parent = $null;           Collapsible = $false; Expanded = $false; DefaultExpanded = $false; Checked = $true;  Default = $true;  Label = "Device Manager Hardware & Driver Error Check (PnP fault codes)" }
        [PSCustomObject]@{ Kind = "Task";      Key = "WmiServicesCheck";     Group = "SystemHealth"; Parent = $null;           Collapsible = $false; Expanded = $false; DefaultExpanded = $false; Checked = $true;  Default = $true;  Label = "WMI Repository & Core Services Check (post-run WMI salvage)" }
        [PSCustomObject]@{ Kind = "Task";      Key = "DefenderQuickScan";    Group = "SystemHealth"; Parent = $null;           Collapsible = $false; Expanded = $false; DefaultExpanded = $false; Checked = $true;  Default = $true;  Label = "Microsoft Defender Quick Malware Scan (active memory & startup)" }
        [PSCustomObject]@{ Kind = "Task";      Key = "NtfsScan";             Group = "SystemHealth"; Parent = $null;           Collapsible = $false; Expanded = $false; DefaultExpanded = $false; Checked = $true;  Default = $true;  Label = "Online NTFS Filesystem Scan (internal NTFS drives)" }
        [PSCustomObject]@{ Kind = "Task";      Key = "DismCheck";            Group = "SystemHealth"; Parent = $null;           Collapsible = $false; Expanded = $false; DefaultExpanded = $false; Checked = $true;  Default = $true;  Label = "DISM Image Check (ScanHealth - repair offered after run)" }
        [PSCustomObject]@{ Kind = "Task";      Key = "SfcScan";              Group = "SystemHealth"; Parent = $null;           Collapsible = $false; Expanded = $false; DefaultExpanded = $false; Checked = $true;  Default = $true;  Label = "System File Checker (SFC /scannow)" }

        [PSCustomObject]@{ Kind = "Group";     Key = "Advanced";             Group = "Advanced";     Parent = $null;           Collapsible = $true;  Expanded = $false; DefaultExpanded = $false; Checked = $false; Default = $false; Label = "GROUP: Advanced" }
        [PSCustomObject]@{ Kind = "Task";      Key = "WslUpdate";            Group = "Advanced";     Parent = $null;           Collapsible = $false; Expanded = $false; DefaultExpanded = $false; Checked = $false; Default = $false; Label = "WSL Platform & Kernel Update (wsl --update)" }
        [PSCustomObject]@{ Kind = "Task";      Key = "WslDistroPackages";    Group = "Advanced";     Parent = $null;           Collapsible = $false; Expanded = $false; DefaultExpanded = $false; Checked = $false; Default = $false; Label = "WSL Distro Package Upgrades (apt/dnf/apk/pacman/zypper)" }
        [PSCustomObject]@{ Kind = "Task";      Key = "WslVhdxCompact";       Group = "Advanced";     Parent = $null;           Collapsible = $false; Expanded = $false; DefaultExpanded = $false; Checked = $false; Default = $false; Label = "WSL2 Virtual Disk Compaction (reclaim unused ext4.vhdx space)" }
        [PSCustomObject]@{ Kind = "Task";      Key = "WinSxsCleanup";        Group = "Advanced";     Parent = $null;           Collapsible = $false; Expanded = $false; DefaultExpanded = $false; Checked = $false; Default = $false; Label = "WinSxS Component Store Cleanup (DISM Analyze + Cleanup)" }
    )
}

function Get-VisibleMaintenanceMenuRows {
    param (
        [Parameter(Mandatory = $true)]
        [object[]]$Rows
    )

    $map = @{}
    foreach ($r in $Rows) { $map[$r.Key] = $r }

    $visible = @()
    foreach ($r in $Rows) {
        if ($r.Kind -eq "Group") {
            $visible += $r
        } elseif ($r.Kind -eq "Task") {
            $grp = $map[$r.Group]
            if (-not $grp -or $grp.Expanded) {
                $visible += $r
            }
        } elseif ($r.Kind -eq "SubToggle") {
            $grp = $map[$r.Group]
            $par = $map[$r.Parent]
            if ((-not $grp -or $grp.Expanded) -and (-not $par -or $par.Expanded)) {
                $visible += $r
            }
        }
    }
    return @($visible)
}

function Get-MaintenanceRowCollapsedSuffix {
    param (
        [Parameter(Mandatory = $true)]
        [object]$Row,
        [Parameter(Mandatory = $true)]
        [object[]]$AllRows,
        [Parameter(Mandatory = $true)]
        [hashtable]$ByKey
    )

    if ((-not $Row.Collapsible) -or $Row.Expanded) {
        return ""
    }

    if ($Row.Kind -eq "Group") {
        $groupTasks = @($AllRows | Where-Object { $_.Kind -eq "Task" -and $_.Group -eq $Row.Key })
        $checkedCount = @($groupTasks | Where-Object { $_.Checked }).Count
        return " ($checkedCount/$($groupTasks.Count) selected)"
    }

    if (-not $Row.Checked) {
        return ""
    }

    switch ($Row.Key) {
        "WindowsUpdate" {
            $drv = $ByKey["WuDrivers"].Checked
            $lat = $ByKey["WuLatestPreview"].Checked
            if ($drv -and $lat) { return " [+Drivers, +Latest]" }
            if ($drv)           { return " [+Drivers]" }
            if ($lat)           { return " [+Latest]" }
            return " [Software only]"
        }
        "WingetUpdates" {
            $m = $ByKey["WingetMachine"].Checked
            $u = $ByKey["WingetUser"].Checked
            if ($m -and $u) { return " [Machine, User]" }
            if ($m)         { return " [Machine only]" }
            if ($u)         { return " [User only]" }
            return ""
        }
        "DiskCleanup" {
            $rb = $ByKey["CleanRecycleBin"].Checked
            $pw = $ByKey["CleanPreviousWindows"].Checked
            if ($rb -and $pw) { return " [+Recycle Bin, +Windows.old]" }
            if ($rb)          { return " [+Recycle Bin]" }
            if ($pw)          { return " [+Windows.old]" }
            return " [System caches only]"
        }
    }
    return ""
}

function Show-MaintenanceMenu {
    $rows = @(New-MaintenanceMenuRows)
    $byKey = @{}
    foreach ($r in $rows) { $byKey[$r.Key] = $r }

    $cursorKey  = $rows[0].Key
    $statusNote = ""

    Write-Host "BE PATIENT: Some tasks can take hours. If truly stuck, just reboot and run WinDetox again." -ForegroundColor Yellow
    Write-Host "RUN MULTIPLE TIMES: Script is not designed to fix everything in one go. Keep running it again and again until you're in the green." -ForegroundColor Yellow
    Write-Host "Select the updates and maintenance tasks to run now:" -ForegroundColor Cyan
    Write-Host "Use " -NoNewline
    Write-Host "Up/Down" -ForegroundColor Yellow -NoNewline
    Write-Host " move, " -NoNewline
    Write-Host "Left/Right" -ForegroundColor Yellow -NoNewline
    Write-Host " fold, " -NoNewline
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

    # Protect against small terminal buffers even if the user expands every collapsible item (33 lines max)
    $maxTotalLines = $rows.Count + 2
    try {
        if ([Console]::BufferHeight -lt ($maxTotalLines + 12)) {
            [Console]::BufferHeight = $maxTotalLines + 14
        }
    } catch {}

    # Pre-allocate only initial visible lines (22 rows + 2 footer = 24 lines) so 30-row terminals do not scroll the header off screen
    $initVisRows    = @(Get-VisibleMaintenanceMenuRows -Rows $rows)
    $initVisLines   = $initVisRows.Count + 2
    $neededNewlines = $initVisLines - 1
    try {
        if (([Console]::CursorTop + $maxTotalLines) -gt [Console]::BufferHeight) {
            $neededNewlines = $maxTotalLines - 1
        }
    } catch {}
    for ($l = 0; $l -lt $neededNewlines; $l++) { Write-Host "" }
    $maxSafeTop = [Math]::Max(0, [Console]::BufferHeight - $maxTotalLines)
    $menuTop    = [Math]::Min($maxSafeTop, [Math]::Max(0, [Console]::CursorTop - $neededNewlines))
    $highWaterLines = $initVisLines

    $ResolveCursorIndex = {
        param([object[]]$VisList, [ref]$KeyRef)
        for ($k = 0; $k -lt $VisList.Count; $k++) {
            if ($VisList[$k].Key -eq $KeyRef.Value) { return $k }
        }
        $curObj = $byKey[$KeyRef.Value]
        if ($curObj -and $curObj.Parent) {
            for ($k = 0; $k -lt $VisList.Count; $k++) {
                if ($VisList[$k].Key -eq $curObj.Parent) {
                    $KeyRef.Value = $curObj.Parent
                    return $k
                }
            }
        }
        if ($curObj -and $curObj.Group) {
            for ($k = 0; $k -lt $VisList.Count; $k++) {
                if ($VisList[$k].Key -eq $curObj.Group) {
                    $KeyRef.Value = $curObj.Group
                    return $k
                }
            }
        }
        $KeyRef.Value = $VisList[0].Key
        return 0
    }

    $DrawMenu = {
        param([object[]]$VisRows, [int]$Sel, [string]$Note, [ref]$HighWater)
        $visCount = $VisRows.Count
        $visLines = $visCount + 2
        $bufH = 30
        try { $bufH = [Math]::Max(1, [Console]::BufferHeight) } catch {}
        if ($menuTop -ge $bufH) {
            $menuTop = 0
            try { Clear-Host } catch {}
        }
        try {
            [Console]::SetCursorPosition(0, $menuTop)
        } catch {
            $menuTop = 0
            try { Clear-Host } catch {}
            [Console]::SetCursorPosition(0, 0)
        }

        for ($i = 0; $i -lt $visCount; $i++) {
            $row = $VisRows[$i]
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
                $foldGlyph = if ($row.Expanded) { "- " } else { "+ " }
                $indent = $foldGlyph
            } elseif ($row.Kind -eq "Task") {
                $mark = if ($row.Checked) { "x" } else { " " }
                if ($row.Collapsible) {
                    $foldGlyph = if ($row.Expanded) { "- " } else { "+ " }
                    $indent = "  $foldGlyph"
                } else {
                    $indent = "    "
                }
            } else {
                $parentRow = $byKey[$row.Parent]
                $mark = if ($row.Checked) { "x" } else { " " }
                $indent = "        "
                if (-not $parentRow.Checked) {
                    $isDimmed = $true
                }
            }

            $collapsedInfo = Get-MaintenanceRowCollapsedSuffix -Row $row -AllRows $rows -ByKey $byKey
            $dimSuffix     = if ($isDimmed) { " (inactive)" } else { "" }
            $rawLine = "{0}{1}[{2}] {3}{4}{5}" -f $prefix, $indent, $mark, $row.Label, $collapsedInfo, $dimSuffix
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
            $selRow = $VisRows[$Sel]
            $hint = if ($selRow.Collapsible -and (-not $selRow.Expanded)) {
                "Right arrow to expand options, Enter to start run"
            } elseif ($selRow.Collapsible -and $selRow.Expanded) {
                "Left arrow to collapse, Enter to start semi-unattended run"
            } else {
                "Press Enter to start semi-unattended run"
            }
            Write-Host (Format-ConsoleLine -Text "  Selected tasks: $selectedTasks   ($hint)") -ForegroundColor DarkCyan -NoNewline
        }

        # Clear any leftover lines below the footer when collapsing an expanded section
        if ($visLines -lt $HighWater.Value) {
            $blankLine = Format-ConsoleLine -Text ""
            for ($clearIdx = $visLines; $clearIdx -lt $HighWater.Value; $clearIdx++) {
                $clearRow = $menuTop + $clearIdx
                if ($clearRow -lt [Console]::BufferHeight) {
                    [Console]::SetCursorPosition(0, $clearRow)
                    Write-Host $blankLine -NoNewline
                }
            }
        }
        if ($visLines -gt $HighWater.Value) {
            $HighWater.Value = $visLines
        }

        # Keep highlighted row inside terminal viewport when expanded beyond window height
        try {
            $anchorOffset = if ($Sel -le 2) { 0 } elseif ($Sel -ge ($visCount - 2)) { $visLines - 1 } else { $Sel }
            $anchorRow = [Math]::Min([Math]::Max(0, $menuTop + $anchorOffset), [Math]::Max(0, [Console]::BufferHeight - 1))
            [Console]::SetCursorPosition(0, $anchorRow)
        } catch {}
    }

    $prevCursorVisible = $true
    try {
        $prevCursorVisible = [Console]::CursorVisible
        [Console]::CursorVisible = $false
    } catch {}

    try {
        $visRows = @(Get-VisibleMaintenanceMenuRows -Rows $rows)
        $selIdx  = & $ResolveCursorIndex -VisList $visRows -KeyRef ([ref]$cursorKey)
        & $DrawMenu -VisRows $visRows -Sel $selIdx -Note $statusNote -HighWater ([ref]$highWaterLines)
        Clear-ConsoleInputBuffer

        while ($true) {
            $key = [Console]::ReadKey($true)
            $statusNote = ""
            $visRows = @(Get-VisibleMaintenanceMenuRows -Rows $rows)
            $selIdx  = & $ResolveCursorIndex -VisList $visRows -KeyRef ([ref]$cursorKey)
            $curRow  = $visRows[$selIdx]

            switch ($key.Key) {
                'UpArrow' {
                    $newIdx = ($selIdx - 1 + $visRows.Count) % $visRows.Count
                    $cursorKey = $visRows[$newIdx].Key
                }
                'DownArrow' {
                    $newIdx = ($selIdx + 1) % $visRows.Count
                    $cursorKey = $visRows[$newIdx].Key
                }
                { $_ -in @('RightArrow', 'OemPlus', 'Add') } {
                    if ($curRow.Collapsible) {
                        if (-not $curRow.Expanded) {
                            $curRow.Expanded = $true
                        } elseif ($key.Key -eq 'RightArrow') {
                            $expandedVis = @(Get-VisibleMaintenanceMenuRows -Rows $rows)
                            $expIdx = & $ResolveCursorIndex -VisList $expandedVis -KeyRef ([ref]$cursorKey)
                            if (($expIdx + 1) -lt $expandedVis.Count) {
                                $cursorKey = $expandedVis[$expIdx + 1].Key
                            }
                        }
                    }
                }
                { $_ -in @('LeftArrow', 'OemMinus', 'Subtract') } {
                    if ($curRow.Collapsible -and $curRow.Expanded) {
                        $curRow.Expanded = $false
                    } elseif ($key.Key -eq 'LeftArrow') {
                        if ($curRow.Kind -eq "SubToggle" -and $curRow.Parent) {
                            $byKey[$curRow.Parent].Expanded = $false
                            $cursorKey = $curRow.Parent
                        } elseif ($curRow.Kind -eq "Task" -and $curRow.Group) {
                            $cursorKey = $curRow.Group
                        }
                    }
                }
                'Spacebar' {
                    $row = $curRow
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
                        if ($r.Collapsible)      { $r.Expanded = $r.DefaultExpanded }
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
                        $curVisLines = $visRows.Count + 2
                        $endRow = [Math]::Min($menuTop + $curVisLines - 1, [Math]::Max(0, [Console]::BufferHeight - 1))
                        try { [Console]::SetCursorPosition(0, $endRow) } catch {}
                        Write-Host ""
                        Write-Host ""
                        $wuEnabled = $byKey["WindowsUpdate"].Checked
                        $wgEnabled = $byKey["WingetUpdates"].Checked
                        $dcEnabled = $byKey["DiskCleanup"].Checked
                        return [PSCustomObject]@{
                            SystemRestorePoint   = $byKey["SystemRestorePoint"].Checked
                            TimeSyncUptime       = $byKey["TimeSyncUptime"].Checked
                            WindowsUpdate        = $wuEnabled
                            WuDrivers            = ($wuEnabled -and $byKey["WuDrivers"].Checked)
                            WuLatestPreview      = ($wuEnabled -and $byKey["WuLatestPreview"].Checked)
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
                            SpoolerBitsCleanup   = $byKey["SpoolerBitsCleanup"].Checked
                            SsdRetrim            = $byKey["SsdRetrim"].Checked
                            DriveSmartCheck      = $byKey["DriveSmartCheck"].Checked
                            DeviceManagerCheck   = $byKey["DeviceManagerCheck"].Checked
                            WmiServicesCheck     = $byKey["WmiServicesCheck"].Checked
                            DefenderQuickScan    = $byKey["DefenderQuickScan"].Checked
                            NtfsScan             = $byKey["NtfsScan"].Checked
                            DismCheck            = $byKey["DismCheck"].Checked
                            SfcScan              = $byKey["SfcScan"].Checked
                            WslUpdate            = $byKey["WslUpdate"].Checked
                            WslDistroPackages    = $byKey["WslDistroPackages"].Checked
                            WslVhdxCompact       = $byKey["WslVhdxCompact"].Checked
                            WinSxsCleanup        = $byKey["WinSxsCleanup"].Checked
                        }
                    }
                }
                'Escape' {
                    $curVisLines = $visRows.Count + 2
                    $endRow = [Math]::Min($menuTop + $curVisLines - 1, [Math]::Max(0, [Console]::BufferHeight - 1))
                    try { [Console]::SetCursorPosition(0, $endRow) } catch {}
                    Write-Host ""
                    Write-Host ""
                    return $null
                }
            }

            $visRows = @(Get-VisibleMaintenanceMenuRows -Rows $rows)
            $selIdx  = & $ResolveCursorIndex -VisList $visRows -KeyRef ([ref]$cursorKey)
            & $DrawMenu -VisRows $visRows -Sel $selIdx -Note $statusNote -HighWater ([ref]$highWaterLines)
        }
    } catch {
        # Fallback to plain Read-Host preset prompt if console cursor/ReadKey APIs fail
        Write-Log "Show-MaintenanceMenu interactive rendering failed ($($_.Exception.Message)); falling back to preset prompt." "WARNING"
        Write-Host ""
        Write-Host "Interactive checklist unavailable in this terminal host. Choose a preset:" -ForegroundColor Yellow
        Write-Host "  [D] Default (Updates, Disk & Storage, System Health) [default]" -ForegroundColor White
        Write-Host "  [A] All tasks (including Advanced: WSL & WinSxS)" -ForegroundColor White
        Write-Host "  [U] Updates only" -ForegroundColor White
        Write-Host "  [Q] Cancel and exit" -ForegroundColor White
        Clear-ConsoleInputBuffer
        while ($true) {
            $presetInput = Read-Host "Select preset (D/A/U/Q) [default: D]"
            $presetKey = if ([string]::IsNullOrWhiteSpace($presetInput)) { "D" } else { $presetInput.Trim().ToUpperInvariant() }
            if ($presetKey -eq "Q") { return $null }
            if ($presetKey -in @("D", "A", "U")) {
                if ($presetKey -eq "A") {
                    foreach ($r in $rows) { if ($r.Kind -eq "Task") { $r.Checked = $true } }
                } elseif ($presetKey -eq "U") {
                    foreach ($r in $rows) { if ($r.Kind -eq "Task") { $r.Checked = ($r.Group -eq "Updates") } }
                }
                $wuEnabled = $byKey["WindowsUpdate"].Checked
                $wgEnabled = $byKey["WingetUpdates"].Checked
                $dcEnabled = $byKey["DiskCleanup"].Checked
                return [PSCustomObject]@{
                    SystemRestorePoint   = $byKey["SystemRestorePoint"].Checked
                    TimeSyncUptime       = $byKey["TimeSyncUptime"].Checked
                    WindowsUpdate        = $wuEnabled
                    WuDrivers            = ($wuEnabled -and $byKey["WuDrivers"].Checked)
                    WuLatestPreview      = ($wuEnabled -and $byKey["WuLatestPreview"].Checked)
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
                    SpoolerBitsCleanup   = $byKey["SpoolerBitsCleanup"].Checked
                    SsdRetrim            = $byKey["SsdRetrim"].Checked
                    DriveSmartCheck      = $byKey["DriveSmartCheck"].Checked
                    DeviceManagerCheck   = $byKey["DeviceManagerCheck"].Checked
                    WmiServicesCheck     = $byKey["WmiServicesCheck"].Checked
                    DefenderQuickScan    = $byKey["DefenderQuickScan"].Checked
                    NtfsScan             = $byKey["NtfsScan"].Checked
                    DismCheck            = $byKey["DismCheck"].Checked
                    SfcScan              = $byKey["SfcScan"].Checked
                    WslUpdate            = $byKey["WslUpdate"].Checked
                    WslDistroPackages    = $byKey["WslDistroPackages"].Checked
                    WslVhdxCompact       = $byKey["WslVhdxCompact"].Checked
                    WinSxsCleanup        = $byKey["WinSxsCleanup"].Checked
                }
            }
            Write-Host "Invalid choice. Enter D, A, U, or Q." -ForegroundColor Yellow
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
        [string[]]$ProtectedNamePatterns = @('^(?i)windetox(\.ps1$|[_-])', '(?i)_WinDetox_Log_', '^winget_user_', '^MaintBootstrap_'),
        [string[]]$ExcludeFilePaths = @()
    )

    $excludedPathSet = @{}
    foreach ($ep in @($ExcludeFilePaths)) {
        if (-not [string]::IsNullOrWhiteSpace($ep)) {
            try { $excludedPathSet[[System.IO.Path]::GetFullPath($ep).ToLowerInvariant()] = $true } catch {}
        }
    }
    foreach ($activePath in @($PSCommandPath, $script:LogFile)) {
        if (-not [string]::IsNullOrWhiteSpace($activePath)) {
            try { $excludedPathSet[[System.IO.Path]::GetFullPath($activePath).ToLowerInvariant()] = $true } catch {}
        }
    }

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
            if ($excludedPathSet.Count -gt 0 -and $excludedPathSet.ContainsKey($file.FullName.ToLowerInvariant())) {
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

function Test-IsEligibleUserProfileEntry {
    param (
        [string]$Sid,
        [string]$RawProfilePath,
        [int]$Special = 0,
        [string]$SystemRootPath = $env:SystemRoot
    )

    if ([string]::IsNullOrWhiteSpace($Sid) -or ($Sid -notmatch '^S-1-(5-21|12-1)-\d+')) {
        return [PSCustomObject]@{ Eligible = $false; Sid = $Sid; ProfilePath = ""; ProfileName = ""; Reason = "NonUserSid" }
    }
    if ($Special -eq 1) {
        return [PSCustomObject]@{ Eligible = $false; Sid = $Sid; ProfilePath = ""; ProfileName = ""; Reason = "SpecialProfile" }
    }
    if ([string]::IsNullOrWhiteSpace($RawProfilePath)) {
        return [PSCustomObject]@{ Eligible = $false; Sid = $Sid; ProfilePath = ""; ProfileName = ""; Reason = "EmptyPath" }
    }

    $expanded = [Environment]::ExpandEnvironmentVariables($RawProfilePath.Trim())
    $fullPath = ""
    try { $fullPath = [System.IO.Path]::GetFullPath($expanded).TrimEnd('\', '/') } catch {
        return [PSCustomObject]@{ Eligible = $false; Sid = $Sid; ProfilePath = ""; ProfileName = ""; Reason = "InvalidPath" }
    }

    if (-not [string]::IsNullOrWhiteSpace($SystemRootPath)) {
        $sysNorm = ""
        try { $sysNorm = [System.IO.Path]::GetFullPath($SystemRootPath).TrimEnd('\', '/') } catch { $sysNorm = $SystemRootPath.TrimEnd('\', '/') }
        if ($fullPath -ieq $sysNorm -or $fullPath.StartsWith("$sysNorm\", [System.StringComparison]::OrdinalIgnoreCase)) {
            return [PSCustomObject]@{ Eligible = $false; Sid = $Sid; ProfilePath = $fullPath; ProfileName = ""; Reason = "InsideSystemRoot" }
        }
    }

    if (-not (Test-Path -LiteralPath $fullPath -PathType Container)) {
        return [PSCustomObject]@{ Eligible = $false; Sid = $Sid; ProfilePath = $fullPath; ProfileName = ""; Reason = "MissingDir" }
    }

    try {
        $dirInfo = New-Object System.IO.DirectoryInfo($fullPath)
        if (($dirInfo.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            return [PSCustomObject]@{ Eligible = $false; Sid = $Sid; ProfilePath = $fullPath; ProfileName = ""; Reason = "ReparsePoint" }
        }
    } catch {
        return [PSCustomObject]@{ Eligible = $false; Sid = $Sid; ProfilePath = $fullPath; ProfileName = ""; Reason = "StatError" }
    }

    $leaf = Split-Path -Leaf $fullPath
    return [PSCustomObject]@{
        Eligible    = $true
        Sid         = $Sid
        ProfilePath = $fullPath
        ProfileName = if ($leaf) { $leaf } else { $Sid }
        Reason      = "OK"
    }
}

function Get-LocalUserProfileRoots {
    $currentSid = ""
    try { $currentSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value } catch {}

    $desktopSid = ""
    $desktopUser = Get-InteractiveDesktopUser
    if ($desktopUser) {
        try {
            $ntAcct = New-Object System.Security.Principal.NTAccount($desktopUser)
            $desktopSid = $ntAcct.Translate([System.Security.Principal.SecurityIdentifier]).Value
        } catch {}
    }

    $activeProfileNorm = ""
    if ($env:USERPROFILE) {
        try { $activeProfileNorm = [System.IO.Path]::GetFullPath($env:USERPROFILE).TrimEnd('\', '/').ToLowerInvariant() } catch {}
    }

    $seen = @{}
    $results = @()

    $profileListPath = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList"
    if (Test-Path -LiteralPath $profileListPath) {
        $subKeys = @(Get-ChildItem -LiteralPath $profileListPath -ErrorAction SilentlyContinue)
        foreach ($sk in $subKeys) {
            $props = Get-ItemProperty -LiteralPath $sk.PSPath -ErrorAction SilentlyContinue
            if (-not $props) { continue }
            $specVal = if ($null -ne $props.Special) { [int]$props.Special } else { 0 }
            $imgPath = if ($props.ProfileImagePath) { [string]$props.ProfileImagePath } else { "" }

            $check = Test-IsEligibleUserProfileEntry -Sid $sk.PSChildName -RawProfilePath $imgPath -Special $specVal
            if (-not $check.Eligible) { continue }

            $normKey = $check.ProfilePath.ToLowerInvariant()
            if ($seen.ContainsKey($normKey)) { continue }
            $seen[$normKey] = $true

            $isActive = ($currentSid -and ($check.Sid -ieq $currentSid)) -or
                        ($desktopSid -and ($check.Sid -ieq $desktopSid)) -or
                        ($activeProfileNorm -and ($normKey -eq $activeProfileNorm))

            $results += [PSCustomObject]@{
                Sid          = $check.Sid
                ProfilePath  = $check.ProfilePath
                ProfileName  = $check.ProfileName
                IsActiveUser = [bool]$isActive
            }
        }
    }

    if ($env:USERPROFILE) {
        $fallbackCheck = Test-IsEligibleUserProfileEntry -Sid "S-1-5-21-0-0-0-1000" -RawProfilePath $env:USERPROFILE -Special 0
        if ($fallbackCheck.Eligible) {
            $fbKey = $fallbackCheck.ProfilePath.ToLowerInvariant()
            if (-not $seen.ContainsKey($fbKey)) {
                $seen[$fbKey] = $true
                $results += [PSCustomObject]@{
                    Sid          = if ($currentSid) { $currentSid } else { "CurrentUser" }
                    ProfilePath  = $fallbackCheck.ProfilePath
                    ProfileName  = $fallbackCheck.ProfileName
                    IsActiveUser = $true
                }
            }
        }
    }

    return $results.ToArray()
}

function Build-MultiProfileTempSweepTargets {
    param (
        [object[]]$Profiles = @(),
        [string]$CurrentEnvTemp = $env:TEMP,
        [string]$CurrentLocalAppData = $env:LOCALAPPDATA,
        [string]$SystemRootPath = $env:SystemRoot,
        [string]$ProgramDataPath = $env:ProgramData,
        [datetime]$Cutoff24h = (Get-Date).AddHours(-24)
    )

    $seenPaths = @{}
    $targets = New-Object System.Collections.Generic.List[object]

    $AddUniqueTarget = {
        param([string]$Label, [string]$TargetPath, [Nullable[datetime]]$OlderThan, [string[]]$Exclude = @())
        if ([string]::IsNullOrWhiteSpace($TargetPath)) { return }
        $norm = ""
        try { $norm = [System.IO.Path]::GetFullPath($TargetPath).TrimEnd('\', '/').ToLowerInvariant() } catch { return }
        if ($seenPaths.ContainsKey($norm)) { return }
        $seenPaths[$norm] = $true
        $targets.Add([PSCustomObject]@{
            Label     = $Label
            Path      = $TargetPath
            OlderThan = $OlderThan
            Exclude   = $Exclude
        }) | Out-Null
    }

    if (-not [string]::IsNullOrWhiteSpace($CurrentEnvTemp)) {
        & $AddUniqueTarget -Label "Active TEMP (>24h)" -TargetPath $CurrentEnvTemp -OlderThan $Cutoff24h -Exclude @("WinGet")
    }

    foreach ($prof in @($Profiles)) {
        if (-not $prof -or [string]::IsNullOrWhiteSpace($prof.ProfilePath)) { continue }
        $pName = if ($prof.ProfileName) { $prof.ProfileName } else { Split-Path -Leaf $prof.ProfilePath }
        $localApp = Join-Path -Path $prof.ProfilePath -ChildPath "AppData\Local"
        $wgCutoff = if ($prof.IsActiveUser) { $null } else { $Cutoff24h }
        $wgSuffix = if ($prof.IsActiveUser) { "" } else { " (>24h)" }

        & $AddUniqueTarget -Label "Profile [$pName] TEMP (>24h)"                  -TargetPath (Join-Path -Path $localApp -ChildPath "Temp")                                                                    -OlderThan $Cutoff24h -Exclude @("WinGet")
        & $AddUniqueTarget -Label "Profile [$pName] CrashDumps (>24h)"            -TargetPath (Join-Path -Path $localApp -ChildPath "CrashDumps")                                                              -OlderThan $Cutoff24h -Exclude @()
        & $AddUniqueTarget -Label "Profile [$pName] WER Reports (>24h)"           -TargetPath (Join-Path -Path $localApp -ChildPath "Microsoft\Windows\WER")                                                   -OlderThan $Cutoff24h -Exclude @()
        & $AddUniqueTarget -Label "Profile [$pName] WinGet Cache$wgSuffix"        -TargetPath (Join-Path -Path $localApp -ChildPath "Temp\WinGet")                                                             -OlderThan $wgCutoff  -Exclude @()
        & $AddUniqueTarget -Label "Profile [$pName] WinGet TempState$wgSuffix"    -TargetPath (Join-Path -Path $localApp -ChildPath "Packages\Microsoft.DesktopAppInstaller_8wekyb3d8bbwe\TempState")          -OlderThan $wgCutoff  -Exclude @()
    }

    if (-not [string]::IsNullOrWhiteSpace($CurrentLocalAppData)) {
        & $AddUniqueTarget -Label "Active User CrashDumps (>24h)"     -TargetPath (Join-Path -Path $CurrentLocalAppData -ChildPath "CrashDumps")                                                     -OlderThan $Cutoff24h -Exclude @()
        & $AddUniqueTarget -Label "Active User WER Reports (>24h)"    -TargetPath (Join-Path -Path $CurrentLocalAppData -ChildPath "Microsoft\Windows\WER")                                          -OlderThan $Cutoff24h -Exclude @()
        & $AddUniqueTarget -Label "Active User WinGet Cache"          -TargetPath (Join-Path -Path $CurrentLocalAppData -ChildPath "Temp\WinGet")                                                    -OlderThan $null      -Exclude @()
        & $AddUniqueTarget -Label "Active User WinGet TempState"      -TargetPath (Join-Path -Path $CurrentLocalAppData -ChildPath "Packages\Microsoft.DesktopAppInstaller_8wekyb3d8bbwe\TempState") -OlderThan $null      -Exclude @()
    }

    if (-not [string]::IsNullOrWhiteSpace($SystemRootPath)) {
        & $AddUniqueTarget -Label "Windows Temp (>24h)" -TargetPath (Join-Path -Path $SystemRootPath -ChildPath "Temp") -OlderThan $Cutoff24h -Exclude @()
    }
    if (-not [string]::IsNullOrWhiteSpace($ProgramDataPath)) {
        & $AddUniqueTarget -Label "System WER Reports (>24h)" -TargetPath (Join-Path -Path $ProgramDataPath -ChildPath "Microsoft\Windows\WER") -OlderThan $Cutoff24h -Exclude @()
    }

    return $targets.ToArray()
}

function Test-IsAbandonedBitsJob {
    param (
        [string]$JobState,
        [Nullable[datetime]]$Timestamp,
        [datetime]$ReferenceTime = (Get-Date)
    )

    if ([string]::IsNullOrWhiteSpace($JobState) -or $null -eq $Timestamp) {
        return $false
    }
    if ($Timestamp -le [datetime]::MinValue.AddYears(1)) {
        return $false
    }

    $ageHours = ($ReferenceTime - [datetime]$Timestamp).TotalHours
    if ($JobState -in @("Error", "TransientError") -and $ageHours -ge 24.0) {
        return $true
    }
    if ($JobState -eq "Suspended" -and $ageHours -ge 168.0) {
        return $true
    }
    return $false
}

function Invoke-StalePrintSpoolerCleanup {
    param (
        [string]$SpoolFolder = (Join-Path -Path $env:SystemRoot -ChildPath "System32\spool\PRINTERS"),
        [datetime]$OlderThan = (Get-Date).AddHours(-24)
    )

    if ([string]::IsNullOrWhiteSpace($SpoolFolder) -or (-not (Test-Path -LiteralPath $SpoolFolder -PathType Container))) {
        return [PSCustomObject]@{
            Exists            = $false
            DeletedFiles      = 0
            DeletedBytes      = [int64]0
            SkippedLocked     = 0
            ActiveRecentFiles = 0
            SpoolerCycled     = $false
            RestartWarning    = $false
        }
    }

    $dirInfo = New-Object System.IO.DirectoryInfo($SpoolFolder)
    if (($dirInfo.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        return [PSCustomObject]@{
            Exists            = $true
            DeletedFiles      = 0
            DeletedBytes      = [int64]0
            SkippedLocked     = 0
            ActiveRecentFiles = 0
            SpoolerCycled     = $false
            RestartWarning    = $false
        }
    }

    $allFiles = @()
    try { $allFiles = @($dirInfo.GetFiles()) } catch {}

    $staleFiles  = New-Object System.Collections.Generic.List[System.IO.FileInfo]
    $recentCount = 0

    foreach ($f in $allFiles) {
        if (($f.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
        if ($f.Extension -notmatch '^\.(?i)(spl|shd|tmp)$') { continue }
        if ($f.LastWriteTime -lt $OlderThan) {
            $staleFiles.Add($f) | Out-Null
        } else {
            $recentCount++
        }
    }

    if ($staleFiles.Count -eq 0) {
        return [PSCustomObject]@{
            Exists            = $true
            DeletedFiles      = 0
            DeletedBytes      = [int64]0
            SkippedLocked     = 0
            ActiveRecentFiles = $recentCount
            SpoolerCycled     = $false
            RestartWarning    = $false
        }
    }

    $deletedFiles   = 0
    $deletedBytes   = [int64]0
    $skippedLocked  = 0
    $spoolerCycled  = $false
    $restartWarning = $false

    $spoolSvc   = Get-Service -Name "Spooler" -ErrorAction SilentlyContinue
    $shouldStop = ($recentCount -eq 0) -and ($null -ne $spoolSvc) -and ($spoolSvc.Status -eq "Running")

    try {
        if ($shouldStop) {
            try {
                Stop-Service -Name "Spooler" -Force -ErrorAction Stop
                $spoolSvc.Refresh()
                $spoolSvc.WaitForStatus("Stopped", [TimeSpan]::FromSeconds(15))
                $spoolerCycled = $true
            } catch {}
        }

        foreach ($f in $staleFiles) {
            $len = [int64]0
            try { $len = $f.Length } catch {}
            try {
                if ($f.IsReadOnly) { $f.IsReadOnly = $false }
                $f.Delete()
                $deletedFiles++
                $deletedBytes += $len
            } catch {
                $skippedLocked++
            }
        }
    } finally {
        if ($shouldStop) {
            try {
                Start-Service -Name "Spooler" -ErrorAction Stop
                $spoolSvc.Refresh()
                $spoolSvc.WaitForStatus("Running", [TimeSpan]::FromSeconds(15))
            } catch {
                $restartWarning = $true
            }
        }
    }

    return [PSCustomObject]@{
        Exists            = $true
        DeletedFiles      = $deletedFiles
        DeletedBytes      = $deletedBytes
        SkippedLocked     = $skippedLocked
        ActiveRecentFiles = $recentCount
        SpoolerCycled     = $spoolerCycled
        RestartWarning    = $restartWarning
    }
}

function Invoke-AbandonedBitsCleanup {
    param (
        [datetime]$ReferenceTime = (Get-Date)
    )

    $bitsSvc = Get-Service -Name "BITS" -ErrorAction SilentlyContinue
    if (-not $bitsSvc -or $bitsSvc.StartType -eq "Disabled") {
        return [PSCustomObject]@{
            Skipped      = $true
            Reason       = "BITS service is disabled or unavailable"
            InspectedJobs = 0
            RemovedJobs  = 0
            FailedJobs   = 0
            RemovedNames = @()
        }
    }

    if (-not (Get-Command Get-BitsTransfer -ErrorAction SilentlyContinue)) {
        return [PSCustomObject]@{
            Skipped       = $true
            Reason        = "BitsTransfer module cmdlets are not available"
            InspectedJobs = 0
            RemovedJobs   = 0
            FailedJobs    = 0
            RemovedNames  = @()
        }
    }

    $jobs = @()
    try {
        $jobs = @(Get-BitsTransfer -AllUsers -ErrorAction Stop)
    } catch {
        return [PSCustomObject]@{
            Skipped       = $true
            Reason        = "Could not enumerate BITS queue ($($_.Exception.Message))"
            InspectedJobs = 0
            RemovedJobs   = 0
            FailedJobs    = 0
            RemovedNames  = @()
        }
    }

    $removedCount = 0
    $failedCount  = 0
    $removedNames = @()

    foreach ($job in $jobs) {
        $stateStr = [string]$job.JobState
        $ts = $null
        if ($null -ne $job.ModificationTime -and [datetime]$job.ModificationTime -gt [datetime]::MinValue.AddYears(1)) {
            $ts = [datetime]$job.ModificationTime
        } elseif ($null -ne $job.CreationTime -and [datetime]$job.CreationTime -gt [datetime]::MinValue.AddYears(1)) {
            $ts = [datetime]$job.CreationTime
        }

        if (-not (Test-IsAbandonedBitsJob -JobState $stateStr -Timestamp $ts -ReferenceTime $ReferenceTime)) {
            continue
        }

        $disp = if ($job.DisplayName) { [string]$job.DisplayName } else { [string]$job.JobId }
        try {
            Remove-BitsTransfer -BitsJob $job -ErrorAction Stop
            $removedCount++
            $removedNames += "$disp ($stateStr)"
        } catch {
            $failedCount++
        }
    }

    return [PSCustomObject]@{
        Skipped       = $false
        Reason        = ""
        InspectedJobs = $jobs.Count
        RemovedJobs   = $removedCount
        FailedJobs    = $failedCount
        RemovedNames  = $removedNames
    }
}

function Build-DiskpartCompactScript {
    param (
        [Parameter(Mandatory = $true)]
        [string]$VhdxPath,
        [switch]$DetachOnly
    )

    $cleanPath = ($VhdxPath -replace '^\\\\\?\\', '').Trim()
    if ([string]::IsNullOrWhiteSpace($cleanPath) -or $cleanPath.Contains('"') -or $cleanPath -match '[\r\n]') {
        throw "Invalid VHDX path for diskpart script: '$VhdxPath'"
    }

    if ($DetachOnly) {
        return @(
            "select vdisk file=`"$cleanPath`"",
            "detach vdisk",
            "exit"
        ) -join "`r`n"
    }

    return @(
        "select vdisk file=`"$cleanPath`"",
        "attach vdisk readonly",
        "compact vdisk",
        "detach vdisk",
        "exit"
    ) -join "`r`n"
}

function Invoke-BoundedWslCommand {
    param (
        [Parameter(Mandatory = $true)]
        [string]$WslPath,
        [Parameter(Mandatory = $true)]
        [string]$Arguments,
        [int]$TimeoutSeconds = 30
    )

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $WslPath
    $psi.Arguments = $Arguments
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

    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $timedOut = $false

    try {
        while (-not $proc.WaitForExit(500)) {
            if ($sw.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
                $timedOut = $true
                try { $proc.Kill() } catch {}
                break
            }
        }
        if ($timedOut) {
            return [PSCustomObject]@{ TimedOut = $true; ExitCode = -1; Output = "" }
        }
        $outStr = (($outTask.GetAwaiter().GetResult() + "`n" + $errTask.GetAwaiter().GetResult()) -replace "`0", "").Trim()
        return [PSCustomObject]@{ TimedOut = $false; ExitCode = [int]$proc.ExitCode; Output = $outStr }
    } finally {
        $sw.Stop()
        $proc.Dispose()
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
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $timedOut = $false
        $stdout = ""
        $code = -1

        try {
            while (-not $proc.WaitForExit(500)) {
                if ($sw.Elapsed.TotalSeconds -ge 15) {
                    $timedOut = $true
                    try { $proc.Kill() } catch {}
                    break
                }
            }
            if (-not $timedOut) {
                $stdout = if ($stdoutTask.Wait(3000)) { ($stdoutTask.GetAwaiter().GetResult() -replace "`0", "").Trim() } else { "" }
                $null   = if ($stderrTask.Wait(3000)) { $stderrTask.GetAwaiter().GetResult() } else { "" }
                $code   = [int]$proc.ExitCode
            }
        } finally {
            $sw.Stop()
            try { if (-not $proc.HasExited) { $proc.Kill() } } catch {}
            $proc.Dispose()
        }

        if ($timedOut) {
            return [PSCustomObject]@{
                Installed     = $false
                WslPath       = $wslExe
                WslVersion    = $null
                KernelVersion = $null
                ExitCode      = -1
                RawOutput     = "Timed out after 15s"
            }
        }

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

function ConvertTo-WslDistroRecord {
    param (
        [string]$DistroGuid = "",
        [Parameter(Mandatory = $true)]
        [string]$DistroName,
        [string]$RawBasePath = "",
        [string]$VhdFileName = "ext4.vhdx",
        [int]$Version = 2,
        [int]$Flags = 0,
        [string]$OwnerSid = "",
        [string]$OwnerProfilePath = ""
    )

    $cleanBase = ""
    if (-not [string]::IsNullOrWhiteSpace($RawBasePath)) {
        $rawTrimmed = $RawBasePath.Trim()
        if (-not [string]::IsNullOrWhiteSpace($OwnerProfilePath)) {
            $ownerProfNorm = $OwnerProfilePath.TrimEnd('\', '/')
            $ownerLocalApp = Join-Path -Path $ownerProfNorm -ChildPath "AppData\Local"
            $rawTrimmed = [regex]::Replace($rawTrimmed, '(?i)%LOCALAPPDATA%', $ownerLocalApp.Replace('$', '$$'))
            $rawTrimmed = [regex]::Replace($rawTrimmed, '(?i)%USERPROFILE%', $ownerProfNorm.Replace('$', '$$'))
        }
        $expanded  = [Environment]::ExpandEnvironmentVariables($rawTrimmed)
        $cleanBase = ($expanded -replace '^\\\\\?\\', '').Trim()
    }

    $effVhdName = if ([string]::IsNullOrWhiteSpace($VhdFileName)) { "ext4.vhdx" } else { $VhdFileName.Trim() }
    $vhdxPath   = if (-not [string]::IsNullOrWhiteSpace($cleanBase)) { Join-Path -Path $cleanBase -ChildPath $effVhdName } else { "" }
    $isWsl2     = ($Version -eq 2) -or (($Flags -band 8) -ne 0)
    $isAppliance = ($DistroName -match '^(?i)(docker-desktop(-data)?|rancher-desktop(-data)?|podman-machine.*)$')

    return [PSCustomObject]@{
        Guid        = $DistroGuid
        Name        = $DistroName
        BasePath    = $cleanBase
        VhdFileName = $effVhdName
        VhdxPath    = $vhdxPath
        IsWsl2      = $isWsl2
        IsAppliance = $isAppliance
        OwnerSid    = $OwnerSid
    }
}

function Format-WslExecArguments {
    param (
        [string]$DistroGuid = "",
        [Parameter(Mandatory = $true)]
        [string]$DistroName,
        [Parameter(Mandatory = $true)]
        [string]$PosixCommand
    )

    # WSL 3.x uses a raw command-line parser that keeps literal quotes on -d "Ubuntu-24.04" (causing WSL_E_DISTRO_NOT_FOUND).
    # Prefer --distribution-id {GUID} (zero spaces, zero quotes) and only quote -d names that actually contain whitespace.
    if ($DistroGuid -match '^\{[0-9A-Fa-f\-]+\}$') {
        return "--distribution-id $DistroGuid -u root -e sh -c `"$PosixCommand`""
    }
    $nameToken = if ($DistroName -match '\s') { "`"$DistroName`"" } else { $DistroName }
    return "-d $nameToken -u root -e sh -c `"$PosixCommand`""
}

function Format-WslTerminateArguments {
    param (
        [Parameter(Mandatory = $true)]
        [string]$DistroName
    )

    $nameToken = if ($DistroName -match '\s') { "`"$DistroName`"" } else { $DistroName }
    return "--terminate $nameToken"
}

function Get-RegisteredWslDistros {
    param (
        [switch]$CurrentUserOnly
    )

    $currentSid = ""
    try { $currentSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value } catch {}

    $lxssRoots = New-Object System.Collections.Generic.List[object]
    if (Test-Path -LiteralPath "HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss") {
        $lxssRoots.Add([PSCustomObject]@{ Path = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss"; Sid = $currentSid; IsCurrentUser = $true }) | Out-Null
    }

    if (-not $CurrentUserOnly) {
        try {
            $hkuChildren = @(Get-ChildItem -LiteralPath "Registry::HKEY_USERS" -ErrorAction SilentlyContinue)
            foreach ($hive in $hkuChildren) {
                $sidName = $hive.PSChildName
                if ($sidName -notmatch '^S-1-(5-21|12-1)-\d+') { continue }
                if ($sidName -match '_Classes$') { continue }
                if ($currentSid -and ($sidName -ieq $currentSid)) { continue }
                $candLxss = "Registry::HKEY_USERS\$sidName\Software\Microsoft\Windows\CurrentVersion\Lxss"
                if (Test-Path -LiteralPath $candLxss) {
                    $lxssRoots.Add([PSCustomObject]@{ Path = $candLxss; Sid = $sidName; IsCurrentUser = $false }) | Out-Null
                }
            }
        } catch {}
    }

    $seenKeys = @{}
    $distros  = @()
    $profileBySid = @{}
    try {
        foreach ($skProf in @(Get-ChildItem -LiteralPath "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList" -ErrorAction SilentlyContinue)) {
            $pProps = Get-ItemProperty -LiteralPath $skProf.PSPath -ErrorAction SilentlyContinue
            if ($pProps -and $pProps.ProfileImagePath) {
                $profileBySid[$skProf.PSChildName.ToLowerInvariant()] = [Environment]::ExpandEnvironmentVariables(([string]$pProps.ProfileImagePath).Trim())
            }
        }
    } catch {}

    foreach ($root in $lxssRoots) {
        $ownerProfPath = ""
        if ($root.Sid -and $profileBySid.ContainsKey($root.Sid.ToLowerInvariant())) {
            $ownerProfPath = $profileBySid[$root.Sid.ToLowerInvariant()]
        }
        $subKeys = @(Get-ChildItem -LiteralPath $root.Path -ErrorAction SilentlyContinue)
        foreach ($sk in $subKeys) {
            if ($sk.PSChildName -notmatch '^\{[0-9A-Fa-f\-]+\}$') { continue }
            $props = Get-ItemProperty -LiteralPath $sk.PSPath -ErrorAction SilentlyContinue
            if (-not $props -or [string]::IsNullOrWhiteSpace($props.DistributionName)) { continue }

            $verVal   = if ($null -ne $props.Version) { [int]$props.Version } else { 2 }
            $flagsVal = if ($null -ne $props.Flags)   { [int]$props.Flags }   else { 0 }
            $vhdName  = if ($props.VhdFileName)       { [string]$props.VhdFileName } else { "ext4.vhdx" }
            $rawBase  = if ($props.BasePath)          { [string]$props.BasePath } else { "" }

            $rec = ConvertTo-WslDistroRecord `
                -DistroGuid $sk.PSChildName `
                -DistroName ([string]$props.DistributionName) `
                -RawBasePath $rawBase `
                -VhdFileName $vhdName `
                -Version $verVal `
                -Flags $flagsVal `
                -OwnerSid $root.Sid `
                -OwnerProfilePath $ownerProfPath

            $dedupKey = if ($rec.VhdxPath) { $rec.VhdxPath.ToLowerInvariant() } else { ("{0}|{1}" -f $root.Sid, $rec.Name).ToLowerInvariant() }
            if (-not $seenKeys.ContainsKey($dedupKey)) {
                $seenKeys[$dedupKey] = $true
                $distros += $rec
            }
        }
    }

    return @($distros)
}

function ConvertFrom-SystemRestoreCreationTime {
    param ([object]$RawCreationTime)

    if ($null -eq $RawCreationTime) { return $null }
    if ($RawCreationTime -is [datetime]) {
        $dtVal = [datetime]$RawCreationTime
        if ($dtVal.Kind -eq [System.DateTimeKind]::Utc) { return $dtVal.ToLocalTime() }
        return $dtVal
    }

    $str = ([string]$RawCreationTime).Trim()
    if ([string]::IsNullOrWhiteSpace($str)) { return $null }

    try {
        if ("System.Management.ManagementDateTimeConverter" -as [type]) {
            return [System.Management.ManagementDateTimeConverter]::ToDateTime($str)
        }
    } catch {}

    if ($str -match '^(\d{14})\.\d{6}([+-]\d{3})$') {
        try {
            $baseDt = [datetime]::ParseExact($Matches[1], "yyyyMMddHHmmss", [System.Globalization.CultureInfo]::InvariantCulture)
            $offsetMin = [int]$Matches[2]
            $utcDt = [datetime]::SpecifyKind($baseDt.AddMinutes(-$offsetMin), [System.DateTimeKind]::Utc)
            return $utcDt.ToLocalTime()
        } catch {}
    }

    $parsed = [datetime]::MinValue
    if ([datetime]::TryParse($str, [ref]$parsed)) {
        return $parsed
    }
    return $null
}

function Classify-SystemRestoreCreateOutcome {
    param (
        [Nullable[int]]$ReturnValue = $null,
        [string]$Description = "WinDetox Pre-Maintenance",
        [string]$ExceptionMessage = "",
        [int]$HResult = 0,
        [string]$FullyQualifiedErrorId = "",
        [Nullable[int64]]$CimErrorCode = $null
    )

    if ($null -ne $ReturnValue) {
        if ($ReturnValue -eq 0) {
            return [PSCustomObject]@{
                Status  = "Success"
                Message = "Created pre-maintenance System Restore Point ('$Description')."
            }
        }
        if ($ReturnValue -eq 1058 -or $ReturnValue -eq -2147023838) {
            return [PSCustomObject]@{
                Status  = "Skipped"
                Message = "System Protection is turned off on the system drive; skipping restore point."
            }
        }
        return [PSCustomObject]@{
            Status  = "Warning"
            Message = "SystemRestore.CreateRestorePoint returned non-zero status code $ReturnValue; continuing maintenance."
        }
    }

    $hrWin32  = ([int64]$HResult) -band 0xFFFF
    $cimWin32 = if ($null -ne $CimErrorCode) { ([int64]$CimErrorCode) -band 0xFFFF } else { [int64]0 }
    $cleanMsg = if ($ExceptionMessage) { $ExceptionMessage.Trim() } else { "Unknown error" }
    $isDisabled = ($hrWin32 -eq 1058) -or
                  ($cimWin32 -eq 1058) -or
                  ($FullyQualifiedErrorId -match '0x80070422|\b1058\b') -or
                  ($cleanMsg -match '(?i)(0x80070422|no enabled devices associated with it|cannot be started, either because it is disabled)')

    if ($isDisabled) {
        return [PSCustomObject]@{
            Status  = "Skipped"
            Message = "System Protection is turned off on the system drive; skipping restore point."
        }
    }

    return [PSCustomObject]@{
        Status  = "Warning"
        Message = "Could not create System Restore Point ($cleanMsg); continuing maintenance."
    }
}

function Initialize-SystemRestoreNativeHelper {
    if (-not ("WinDetoxSystemRestoreNative" -as [type])) {
        $cs = @'
using System;
using System.Runtime.InteropServices;

public static class WinDetoxSystemRestoreNative {
    public const uint BEGIN_SYSTEM_CHANGE = 100;
    public const uint END_SYSTEM_CHANGE   = 101;
    public const uint MODIFY_SETTINGS     = 12;

    [StructLayout(LayoutKind.Sequential, Pack = 1, CharSet = CharSet.Unicode)]
    public struct RESTOREPOINTINFOW {
        public uint dwEventType;
        public uint dwRestorePtType;
        public long llSequenceNumber;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)]
        public string szDescription;
    }

    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    public struct STATEMGRSTATUS {
        public uint nStatus;
        public long llSequenceNumber;
    }

    [DllImport("srclient.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool SRSetRestorePointW(
        ref RESTOREPOINTINFOW pRestorePtSpec,
        out STATEMGRSTATUS pSMgrStatus
    );

    public static uint CreatePoint(string description, uint restorePointType) {
        string safeDesc = string.IsNullOrEmpty(description) ? "WinDetox Pre-Maintenance" : description;
        if (safeDesc.Length >= 255) {
            safeDesc = safeDesc.Substring(0, 254);
        }

        RESTOREPOINTINFOW beginInfo = new RESTOREPOINTINFOW();
        beginInfo.dwEventType      = BEGIN_SYSTEM_CHANGE;
        beginInfo.dwRestorePtType  = restorePointType;
        beginInfo.llSequenceNumber = 0;
        beginInfo.szDescription    = safeDesc;

        STATEMGRSTATUS beginStatus;
        bool ok = SRSetRestorePointW(ref beginInfo, out beginStatus);
        if (!ok || beginStatus.nStatus != 0) {
            if (beginStatus.nStatus != 0) {
                return beginStatus.nStatus;
            }
            int lastErr = Marshal.GetLastWin32Error();
            return (lastErr != 0) ? (uint)lastErr : 1u;
        }

        RESTOREPOINTINFOW endInfo = new RESTOREPOINTINFOW();
        endInfo.dwEventType      = END_SYSTEM_CHANGE;
        endInfo.dwRestorePtType  = restorePointType;
        endInfo.llSequenceNumber = beginStatus.llSequenceNumber;
        endInfo.szDescription    = safeDesc;

        STATEMGRSTATUS endStatus;
        bool endOk = SRSetRestorePointW(ref endInfo, out endStatus);
        if (!endOk && endStatus.nStatus != 0) {
            return endStatus.nStatus;
        }
        return 0u;
    }
}
'@
        Add-Type -TypeDefinition $cs -ErrorAction Stop | Out-Null
    }
}

function Get-RecentSystemRestorePoint {
    param (
        [int]$LookbackMinutes = 1470
    )

    $newestDt   = $null
    $newestDesc = ""

    # 1. Primary source: Application Event Log (Provider 'System Restore', Event ID 8194).
    # Works reliably on Windows 11 26H1+ even when root\default:SystemRestore WMI NetworkServiceHost fails with 0x80070005.
    try {
        $since = (Get-Date).AddMinutes(-([Math]::Max(60, $LookbackMinutes)))
        $srEvents = @(Get-WinEvent -FilterHashtable @{
            LogName      = "Application"
            ProviderName = "System Restore"
            Id           = 8194
            StartTime    = $since
        } -MaxEvents 10 -ErrorAction SilentlyContinue)

        foreach ($ev in $srEvents) {
            if ($null -eq $ev.TimeCreated) { continue }
            $dt = [datetime]$ev.TimeCreated
            if ($null -eq $newestDt -or $dt -gt $newestDt) {
                $newestDt = $dt
                $descVal  = ""
                if ($ev.Properties -and $ev.Properties.Count -ge 2 -and $ev.Properties[1].Value) {
                    $descVal = ([string]$ev.Properties[1].Value).Trim()
                } elseif ($ev.Message -and $ev.Message -match 'Description\s*=\s*([^\)\r\n]+)') {
                    $descVal = $Matches[1].Trim()
                }
                $newestDesc = if ($descVal) { $descVal } else { "System Restore Point" }
            }
        }
    } catch {}

    # 2. Secondary fallback: WMI root\default:SystemRestore (if Application Event Log was cleared)
    if ($null -eq $newestDt) {
        try {
            $existingPoints = @(Get-CimInstance -Namespace "root/default" -ClassName "SystemRestore" -ErrorAction Stop)
            foreach ($rp in $existingPoints) {
                $dt = ConvertFrom-SystemRestoreCreationTime -RawCreationTime $rp.CreationTime
                if ($null -ne $dt -and ($null -eq $newestDt -or $dt -gt $newestDt)) {
                    $newestDt   = $dt
                    $newestDesc = if ($rp.Description) { ([string]$rp.Description).Trim() } else { "Restore Point #$($rp.SequenceNumber)" }
                }
            }
        } catch {}
    }

    if ($null -eq $newestDt) {
        return $null
    }

    return [PSCustomObject]@{
        CreationTime = $newestDt
        Description  = $newestDesc
    }
}

function Invoke-PreRunSystemRestorePoint {
    param (
        [string]$Description = "WinDetox Pre-Maintenance",
        [int]$MinThrottleMinutes = 1440,
        [int64]$MinFreeBytes = 4GB
    )

    # 1. Check Group Policy disablement
    $srPolicyPath = "HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\SystemRestore"
    $srPol = Get-ItemProperty -Path $srPolicyPath -ErrorAction SilentlyContinue
    if ($srPol -and $srPol.DisableSR -eq 1) {
        return [PSCustomObject]@{
            Status  = "Skipped"
            Message = "System Restore is disabled by Group Policy (DisableSR=1)."
        }
    }

    # 2. Check Windows 11 Volume Shadow Copy services (VSS & swprv) required by System Restore
    foreach ($svcName in @("VSS", "swprv")) {
        $svc = Get-Service -Name $svcName -ErrorAction SilentlyContinue
        if (-not $svc -or $svc.StartType -eq "Disabled") {
            return [PSCustomObject]@{
                Status  = "Skipped"
                Message = "Required shadow copy service '$svcName' is missing or disabled; System Protection is inactive."
            }
        }
    }

    # 3. Check SystemRestore configuration registry & active protected volumes
    $srRegPath = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore"
    $srReg = Get-ItemProperty -Path $srRegPath -ErrorAction SilentlyContinue
    if (-not $srReg -or $srReg.DisableSR -eq 1 -or ($null -eq $srReg.RPSessionInterval) -or ([int]$srReg.RPSessionInterval -le 0)) {
        return [PSCustomObject]@{
            Status  = "Skipped"
            Message = "System Protection is turned off on this PC (RPSessionInterval=0)."
        }
    }

    try {
        $sppClientsKey = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey("SOFTWARE\Microsoft\Windows NT\CurrentVersion\SPP\Clients", $false)
        if ($null -eq $sppClientsKey) {
            return [PSCustomObject]@{
                Status  = "Skipped"
                Message = "System Protection is turned off on this PC (no protected drives configured)."
            }
        }
        try {
            $rawClients = $sppClientsKey.GetValue("{09F7EDC5-294E-4180-AF6A-FB0E6A0E9513}", $null)
            $protVols   = if ($null -ne $rawClients) { @($rawClients | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) } else { @() }
            if ($protVols.Count -eq 0) {
                return [PSCustomObject]@{
                    Status  = "Skipped"
                    Message = "System Protection is turned off on all drives."
                }
            }
        } finally {
            $sppClientsKey.Dispose()
        }
    } catch {}

    # 4. Free-space safety guard (< 4 GB on system drive)
    $freeBytes = Get-SystemDriveFreeBytes
    if ($null -ne $freeBytes -and $freeBytes -lt $MinFreeBytes) {
        $freeFmt = Format-ByteSize -Bytes $freeBytes
        $minFmt  = Format-ByteSize -Bytes $MinFreeBytes
        return [PSCustomObject]@{
            Status  = "Warning"
            Message = "Low system drive free space ($freeFmt < $minFmt); skipping restore point creation to preserve space for updates."
        }
    }

    # 5. Check 24-hour (or OS SystemRestorePointCreationFrequency) throttle against existing restore points
    $regFreq = if ($null -ne $srReg.SystemRestorePointCreationFrequency) { [int]$srReg.SystemRestorePointCreationFrequency } else { 1440 }
    $effectiveThrottleMin = [Math]::Max($MinThrottleMinutes, $regFreq)

    $recentRp = Get-RecentSystemRestorePoint -LookbackMinutes ($effectiveThrottleMin + 30)
    if ($null -ne $recentRp -and $null -ne $recentRp.CreationTime) {
        $ageMin = ((Get-Date) - [datetime]$recentRp.CreationTime).TotalMinutes
        if ($ageMin -ge -5 -and $ageMin -lt $effectiveThrottleMin) {
            $ageHours = [Math]::Max(0.1, [Math]::Round(([Math]::Max(0.0, $ageMin) / 60.0), 1))
            $createdStr = ([datetime]$recentRp.CreationTime).ToString("yyyy-MM-dd HH:mm")
            return [PSCustomObject]@{
                Status  = "Success"
                Message = "Recent restore point already exists ($ageHours h old, created ${createdStr}: '$($recentRp.Description)'); $([int]($effectiveThrottleMin / 60))h throttle satisfied."
            }
        }
    }

    # 6. Create restore point in-process via native Win32 srclient.dll!SRSetRestorePointW
    # (avoids Windows 11 26H1 srwmi.dll NetworkServiceHost Identify-token 0x80070422/0x80070005 WMI failures)
    try {
        Initialize-SystemRestoreNativeHelper
        $nativeStatus = [int][WinDetoxSystemRestoreNative]::CreatePoint($Description, [uint32]12)
        return (Classify-SystemRestoreCreateOutcome -ReturnValue $nativeStatus -Description $Description)
    } catch {
        # Fallback to WMI root/default:SystemRestore if P/Invoke ever fails to load
        try {
            $cimRes = Invoke-CimMethod -Namespace "root/default" -ClassName "SystemRestore" -MethodName "CreateRestorePoint" -Arguments @{
                Description      = $Description
                RestorePointType = [uint32]12
                EventType        = [uint32]100
            } -ErrorAction Stop

            $retCode = if ($null -ne $cimRes -and $null -ne $cimRes.ReturnValue) { [int]$cimRes.ReturnValue } else { -1 }
            return (Classify-SystemRestoreCreateOutcome -ReturnValue $retCode -Description $Description)
        } catch {
            $errRec  = $_
            $ex      = $errRec.Exception
            $hrVal   = if ($ex) { [int]$ex.HResult } else { 0 }
            $fqid    = if ($errRec.FullyQualifiedErrorId) { [string]$errRec.FullyQualifiedErrorId } else { "" }
            $cimCode = $null
            try {
                if ($ex -and $ex.ErrorData -and $ex.ErrorData.CimInstanceProperties["error_Code"]) {
                    $cimCode = [int64]$ex.ErrorData.CimInstanceProperties["error_Code"].Value
                }
            } catch {}
            return (Classify-SystemRestoreCreateOutcome `
                -Description $Description `
                -ExceptionMessage $(if ($ex) { $ex.Message } else { "$errRec" }) `
                -HResult $hrVal `
                -FullyQualifiedErrorId $fqid `
                -CimErrorCode $cimCode)
        }
    }
}

function Get-KernelUptimeAssessment {
    param (
        [Nullable[datetime]]$LastBootUpTime,
        [datetime]$ReferenceTime = (Get-Date),
        [int]$ThresholdDays = 14,
        [Nullable[int]]$LastBootType = $null
    )

    $bootMode = switch ($LastBootType) {
        0       { "Full restart/cold boot" }
        1       { "Fast Startup hybrid boot" }
        2       { "Resume from hibernation" }
        default { "Standard boot" }
    }

    if ($null -eq $LastBootUpTime) {
        return [PSCustomObject]@{
            Available         = $false
            UptimeDays        = 0.0
            WholeDays         = 0
            ExceedsThreshold  = $false
            IsFastStartupBoot = ($LastBootType -eq 1)
            BootModeLabel     = $bootMode
            RebootReason      = ""
        }
    }

    $rawDays = ($ReferenceTime - [datetime]$LastBootUpTime).TotalDays
    if ($rawDays -lt 0) { $rawDays = 0.0 }
    $roundedDays = [Math]::Round($rawDays, 1)
    $wholeDays   = [int][Math]::Floor($rawDays)
    $exceeds     = ($rawDays -ge [double]$ThresholdDays)
    $reason      = if ($exceeds) {
        "System kernel uptime is $wholeDays days (Restart recommended to refresh Fast Startup hibernated kernel)"
    } else {
        ""
    }

    return [PSCustomObject]@{
        Available         = $true
        UptimeDays        = $roundedDays
        WholeDays         = $wholeDays
        ExceedsThreshold  = $exceeds
        IsFastStartupBoot = ($LastBootType -eq 1)
        BootModeLabel     = $bootMode
        RebootReason      = $reason
    }
}

function Invoke-WindowsTimeSync {
    param (
        [int]$TimeoutSeconds = 20
    )

    $w32Svc = Get-Service -Name "W32Time" -ErrorAction SilentlyContinue
    if (-not $w32Svc) {
        return [PSCustomObject]@{
            Status  = "Skipped"
            Message = "Windows Time service (W32Time) is not present on this installation."
        }
    }
    if ($w32Svc.StartType -eq "Disabled") {
        return [PSCustomObject]@{
            Status  = "Warning"
            Message = "Windows Time service (W32Time) is disabled; clock synchronization skipped."
        }
    }

    if ($w32Svc.Status -ne "Running") {
        try {
            Start-Service -Name "W32Time" -ErrorAction Stop
            $w32Svc.Refresh()
            $w32Svc.WaitForStatus("Running", [TimeSpan]::FromSeconds(10))
        } catch {
            return [PSCustomObject]@{
                Status  = "Warning"
                Message = "Could not start Windows Time service (W32Time): $($_.Exception.Message)"
            }
        }
    }

    $isDomainJoined = $false
    try {
        $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction SilentlyContinue
        if ($cs -and $cs.PartOfDomain) { $isDomainJoined = $true }
    } catch {}

    $w32Exe = Join-Path -Path $env:SystemRoot -ChildPath "System32\w32tm.exe"
    if (-not (Test-Path -LiteralPath $w32Exe)) { $w32Exe = "w32tm.exe" }
    $syncArgs = if ($isDomainJoined) { "/resync" } else { "/resync /rediscover" }
    $modeTag  = if ($isDomainJoined) { "domain hierarchy" } else { "NTP rediscover" }

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)

    $RunW32tm = {
        param([string]$ArgLine)
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $w32Exe
        $psi.Arguments = $ArgLine
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true

        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        $proc.Start() | Out-Null
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $nextBeat = 10
        $timedOut = $false

        try {
            while (-not $proc.WaitForExit(1000)) {
                if ((Get-Date) -ge $deadline) {
                    $timedOut = $true
                    try { $proc.Kill() } catch {}
                    break
                }
                if ($sw.Elapsed.TotalSeconds -ge $nextBeat) {
                    Write-Host (" -> Waiting for Windows Time resync ({0}s elapsed)..." -f [int]$sw.Elapsed.TotalSeconds) -ForegroundColor Gray
                    $nextBeat += 10
                }
            }
            if ($timedOut) {
                return [PSCustomObject]@{ TimedOut = $true; ExitCode = -1; Output = "" }
            }
            $combined = (($outTask.GetAwaiter().GetResult() + "`n" + $errTask.GetAwaiter().GetResult()) -replace "(\r?\n)+", " ").Trim()
            return [PSCustomObject]@{ TimedOut = $false; ExitCode = [int]$proc.ExitCode; Output = $combined }
        } finally {
            $sw.Stop()
            $proc.Dispose()
        }
    }

    $res = & $RunW32tm -ArgLine $syncArgs
    if ((-not $res.TimedOut) -and ($res.ExitCode -ne 0) -and (-not $isDomainJoined) -and (((Get-Date).AddSeconds(5)) -lt $deadline)) {
        Start-Sleep -Milliseconds 1200
        $res = & $RunW32tm -ArgLine "/resync"
    }

    if ($res.TimedOut) {
        return [PSCustomObject]@{
            Status  = "Warning"
            Message = "w32tm.exe timed out after ${TimeoutSeconds}s ($modeTag); network/NTP server may be unreachable."
        }
    }
    if ($res.ExitCode -eq 0) {
        return [PSCustomObject]@{
            Status  = "Success"
            Message = "System clock synchronized via w32tm ($modeTag)."
        }
    }

    $detail = if ($res.Output) { ": $($res.Output)" } else { "" }
    return [PSCustomObject]@{
        Status  = "Warning"
        Message = "w32tm resync exited with code $($res.ExitCode) ($modeTag)$detail"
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

function Enable-WindowsContinuousInnovation {
    param (
        [string]$RegistryPath = "HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings",
        [string]$PolicyPath   = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate",
        [switch]$SkipUsoRefresh
    )

    try {
        if (Test-Path -LiteralPath $PolicyPath) {
            $pol = Get-ItemProperty -Path $PolicyPath -ErrorAction SilentlyContinue
            if ($pol) {
                if ($pol.DisableWindowsUpdateAccess -eq 1 -or $pol.SetDisableUXWUAccess -eq 1) {
                    return [PSCustomObject]@{
                        Enabled       = $false
                        Changed       = $false
                        PolicyBlocked = $true
                        Reason        = "Blocked by Windows Update UX Group Policy"
                        ErrorMessage  = ""
                    }
                }
                if ($null -ne $pol.AllowTemporaryEnterpriseFeatureControl -and [int]$pol.AllowTemporaryEnterpriseFeatureControl -eq 0) {
                    return [PSCustomObject]@{
                        Enabled       = $false
                        Changed       = $false
                        PolicyBlocked = $true
                        Reason        = "Blocked by Group Policy (AllowTemporaryEnterpriseFeatureControl=0)"
                        ErrorMessage  = ""
                    }
                }
            }
        }

        $current = $null
        if (Test-Path -LiteralPath $RegistryPath) {
            $current = (Get-ItemProperty -Path $RegistryPath -Name "IsContinuousInnovationOptedIn" -ErrorAction SilentlyContinue).IsContinuousInnovationOptedIn
        } else {
            New-Item -Path $RegistryPath -Force | Out-Null
        }

        if ($null -ne $current -and [int]$current -eq 1) {
            return [PSCustomObject]@{
                Enabled       = $true
                Changed       = $false
                PolicyBlocked = $false
                Reason        = "Already enabled"
                ErrorMessage  = ""
            }
        }

        Set-ItemProperty -Path $RegistryPath -Name "IsContinuousInnovationOptedIn" -Value 1 -Type DWord -ErrorAction Stop
        try {
            $epochMs = [long]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
            Set-ItemProperty -Path $RegistryPath -Name "CIOptinModified" -Value $epochMs -Type QWord -ErrorAction SilentlyContinue
        } catch {}

        if (-not $SkipUsoRefresh) {
            $usoExe = Join-Path -Path $env:SystemRoot -ChildPath "System32\UsoClient.exe"
            if (Test-Path -LiteralPath $usoExe) {
                try {
                    Start-Process -FilePath $usoExe -ArgumentList "RefreshSettings" -WindowStyle Hidden -Wait -ErrorAction SilentlyContinue
                    Start-Sleep -Seconds 2
                } catch {}
            }
        }

        return [PSCustomObject]@{
            Enabled       = $true
            Changed       = $true
            PolicyBlocked = $false
            Reason        = "Enabled via registry (IsContinuousInnovationOptedIn=1)"
            ErrorMessage  = ""
        }
    } catch {
        return [PSCustomObject]@{
            Enabled       = $false
            Changed       = $false
            PolicyBlocked = $false
            Reason        = "Failed to update registry"
            ErrorMessage  = $_.Exception.Message
        }
    }
}

function Resume-WindowsUpdatesIfPaused {
    param (
        [string]$UxSettingsPath   = "HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings",
        [string]$UpdatePolicyPath = "HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UpdatePolicy\Settings",
        [switch]$SkipUsoRefresh
    )

    $expiryKeys = @("PauseUpdatesExpiryTime", "PauseQualityUpdatesEndTime", "PauseFeatureUpdatesEndTime")
    $allUxPauseKeys = @(
        "PauseUpdatesExpiryTime", "PauseUpdatesStartTime",
        "PauseQualityUpdatesEndTime", "PauseQualityUpdatesStartTime",
        "PauseFeatureUpdatesEndTime", "PauseFeatureUpdatesStartTime"
    )

    $pausedUntil = $null
    $isPolicyPaused = $false
    $hasAnyUxKey = $false

    try {
        if (Test-Path -LiteralPath $UxSettingsPath) {
            $uxProps = Get-ItemProperty -Path $UxSettingsPath -ErrorAction SilentlyContinue
            if ($uxProps) {
                foreach ($k in $allUxPauseKeys) {
                    if ($null -ne $uxProps.PSObject.Properties[$k]) {
                        $hasAnyUxKey = $true
                    }
                }
                foreach ($ek in $expiryKeys) {
                    $val = $uxProps.$ek
                    if ($val) {
                        try {
                            $dt = [datetime]$val
                            if ($dt -gt (Get-Date)) {
                                if ($null -eq $pausedUntil -or $dt -gt $pausedUntil) {
                                    $pausedUntil = $dt
                                }
                            }
                        } catch {}
                    }
                }
            }
        }

        if (Test-Path -LiteralPath $UpdatePolicyPath) {
            $polProps = Get-ItemProperty -Path $UpdatePolicyPath -ErrorAction SilentlyContinue
            if ($polProps) {
                if (($null -ne $polProps.PausedFeatureStatus -and [int]$polProps.PausedFeatureStatus -eq 1) -or
                    ($null -ne $polProps.PausedQualityStatus -and [int]$polProps.PausedQualityStatus -eq 1)) {
                    $isPolicyPaused = $true
                }
            }
        }

        if ((-not $pausedUntil) -and (-not $isPolicyPaused)) {
            return [PSCustomObject]@{
                WasPaused    = $false
                Resumed      = $false
                PausedUntil  = $null
                ErrorMessage = ""
            }
        }

        if ($hasAnyUxKey -and (Test-Path -LiteralPath $UxSettingsPath)) {
            foreach ($k in $allUxPauseKeys) {
                Remove-ItemProperty -Path $UxSettingsPath -Name $k -ErrorAction SilentlyContinue
            }
        }

        if (Test-Path -LiteralPath $UpdatePolicyPath) {
            Set-ItemProperty -Path $UpdatePolicyPath -Name "PausedFeatureStatus" -Value 0 -Type DWord -ErrorAction SilentlyContinue
            Set-ItemProperty -Path $UpdatePolicyPath -Name "PausedQualityStatus" -Value 0 -Type DWord -ErrorAction SilentlyContinue
        }

        if (-not $SkipUsoRefresh) {
            $usoExe = Join-Path -Path $env:SystemRoot -ChildPath "System32\UsoClient.exe"
            if (Test-Path -LiteralPath $usoExe) {
                try {
                    Start-Process -FilePath $usoExe -ArgumentList "RefreshSettings" -WindowStyle Hidden -Wait -ErrorAction SilentlyContinue
                    Start-Sleep -Seconds 2
                } catch {}
            }
        }

        return [PSCustomObject]@{
            WasPaused    = $true
            Resumed      = $true
            PausedUntil  = $pausedUntil
            ErrorMessage = ""
        }
    } catch {
        return [PSCustomObject]@{
            WasPaused    = ($null -ne $pausedUntil -or $isPolicyPaused)
            Resumed      = $false
            PausedUntil  = $pausedUntil
            ErrorMessage = $_.Exception.Message
        }
    }
}

function Get-UsoInteractiveUpdateEvents {
    param (
        [Parameter(Mandatory = $true)]
        [datetime]$Since
    )

    $storeGuid = "855e8a7c-ecb4-4ca3-b045-1dfa50104289"
    $results = New-Object System.Collections.Generic.List[object]

    try {
        $rawEvents = @(Get-WinEvent -FilterHashtable @{
            LogName   = "Microsoft-Windows-WindowsUpdateClient/Operational"
            StartTime = $Since
        } -ErrorAction SilentlyContinue | Sort-Object TimeCreated, RecordId)

        foreach ($ev in $rawEvents) {
            $id = [int]$ev.Id
            if ($id -notin @(19, 20, 25, 26, 27, 41, 43, 44)) { continue }

            $dataMap = @{}
            try {
                $xml = [xml]$ev.ToXml()
                foreach ($node in @($xml.Event.EventData.Data)) {
                    if ($node -and $node.Name) {
                        $dataMap[$node.Name] = [string]$node.'#text'
                    }
                }
            } catch {}

            $svcGuid = if ($dataMap.ContainsKey("serviceGuid")) { ($dataMap["serviceGuid"] -replace '[{}]', '').ToLowerInvariant() } else { "" }
            $title   = if ($dataMap.ContainsKey("updateTitle")) { $dataMap["updateTitle"] } else { "" }

            # Ignore Microsoft Store service scans and Store app packages (handled by Task 2)
            if ($svcGuid -eq $storeGuid) { continue }
            if ($title -and ($title -match '^[0-9A-Za-z]{12}-')) { continue }

            $uCount = 0
            if ($dataMap.ContainsKey("updateCount")) {
                $parsed = 0
                if ([int]::TryParse($dataMap["updateCount"], [ref]$parsed)) { $uCount = $parsed }
            }

            $errCode = if ($dataMap.ContainsKey("errorCode")) { $dataMap["errorCode"] } else { "" }

            $results.Add([PSCustomObject]@{
                RecordId    = [long]$ev.RecordId
                TimeCreated = $ev.TimeCreated
                Id          = $id
                ServiceGuid = $svcGuid
                UpdateCount = $uCount
                Title       = $title
                ErrorCode   = $errCode
            }) | Out-Null
        }
    } catch {}

    return $results.ToArray()
}

function Invoke-UsoInteractiveUpdatePass {
    param (
        [int]$ScanTimeoutSeconds    = 90,
        [int]$InstallTimeoutMinutes = 25
    )

    $usoExe = Join-Path -Path $env:SystemRoot -ChildPath "System32\UsoClient.exe"
    if (-not (Test-Path -LiteralPath $usoExe)) {
        return [PSCustomObject]@{
            Supported           = $false
            FoundCount          = 0
            InstalledTitles     = @()
            FailedTitles        = @()
            FoundNotAutoStarted = $false
            RebootRequired      = $false
            TimedOut            = $false
            ErrorMessage        = "UsoClient.exe not found"
        }
    }

    $dcatGuid = "8b24b027-1dee-babb-9a95-3517dfb9c552"
    $since = (Get-Date).AddSeconds(-1)
    $rebootBefore = $false
    try { $rebootBefore = [bool](Test-IsServicingRebootPending).Pending } catch {}

    Write-Log "Triggering Windows Update Orchestrator interactive scan (UsoClient StartInteractiveScan)..." "INFO"
    Write-Host "Scanning for latest/preview updates via Windows Update Orchestrator..." -ForegroundColor Cyan

    try {
        Start-Process -FilePath $usoExe -ArgumentList "StartInteractiveScan" -WindowStyle Hidden -Wait -ErrorAction Stop
    } catch {
        return [PSCustomObject]@{
            Supported           = $true
            FoundCount          = 0
            InstalledTitles     = @()
            FailedTitles        = @()
            FoundNotAutoStarted = $false
            RebootRequired      = $false
            TimedOut            = $false
            ErrorMessage        = $_.Exception.Message
        }
    }

    $scanDeadline = (Get-Date).AddSeconds($ScanTimeoutSeconds)
    $lastHeartbeat = Get-Date
    $seenRecordIds = @{}
    $startedTitles = @{}
    $installedTitles = New-Object System.Collections.Generic.List[string]
    $failedTitles = New-Object System.Collections.Generic.List[string]
    $foundCount = 0
    $sawDcatZero = $false
    $firstOtherZeroAt = $null
    $sawActivity = $false
    $lastEventAt = Get-Date
    $scanDetectedAt = $null

    $IngestEvents = {
        $evs = @(Get-UsoInteractiveUpdateEvents -Since $since)
        foreach ($ev in $evs) {
            if ($seenRecordIds.ContainsKey($ev.RecordId)) { continue }
            $seenRecordIds[$ev.RecordId] = $true
            $script:usoLastEventAt = Get-Date

            switch ($ev.Id) {
                26 {
                    if ($ev.UpdateCount -gt 0) {
                        $script:usoFoundCount += $ev.UpdateCount
                        if (-not $script:usoScanDetectedAt) { $script:usoScanDetectedAt = Get-Date }
                        Write-Log "Update Orchestrator detected $($ev.UpdateCount) update(s) (Service: $($ev.ServiceGuid))." "INFO"
                        Write-Host " -> Update Orchestrator detected $($ev.UpdateCount) latest/preview update(s); monitoring download & install..." -ForegroundColor Cyan
                    } else {
                        if ($ev.ServiceGuid -eq $dcatGuid) {
                            $script:usoSawDcatZero = $true
                        } elseif (-not $script:usoFirstOtherZeroAt) {
                            $script:usoFirstOtherZeroAt = Get-Date
                        }
                    }
                }
                44 {
                    $script:usoSawActivity = $true
                    if ($ev.Title) { $startedTitles[$ev.Title] = "Downloading" }
                    Write-Log "  [USO] Downloading: $($ev.Title)" "INFO"
                    Write-Host "  - Downloading: $($ev.Title)" -ForegroundColor Gray
                }
                41 {
                    $script:usoSawActivity = $true
                    if ($ev.Title) { $startedTitles[$ev.Title] = "Downloaded" }
                    Write-Log "  [USO] Downloaded: $($ev.Title)" "INFO"
                }
                43 {
                    $script:usoSawActivity = $true
                    if ($ev.Title) { $startedTitles[$ev.Title] = "Installing" }
                    Write-Log "  [USO] Installing: $($ev.Title)" "INFO"
                    Write-Host "  - Installing: $($ev.Title)" -ForegroundColor Cyan
                }
                19 {
                    $script:usoSawActivity = $true
                    if ($ev.Title) {
                        $startedTitles[$ev.Title] = "Installed"
                        if (-not $installedTitles.Contains($ev.Title)) {
                            $installedTitles.Add($ev.Title) | Out-Null
                        }
                    }
                    Write-Log "  [USO] Installed: $($ev.Title)" "SUCCESS"
                    Write-Host "  - Installed: $($ev.Title)" -ForegroundColor Green
                }
                20 {
                    $script:usoSawActivity = $true
                    $failLabel = if ($ev.ErrorCode) { "$($ev.Title) (Error: $($ev.ErrorCode))" } else { $ev.Title }
                    if ($ev.Title) { $startedTitles[$ev.Title] = "Failed" }
                    if ($failLabel -and (-not $failedTitles.Contains($failLabel))) {
                        $failedTitles.Add($failLabel) | Out-Null
                    }
                    Write-Log "  [USO] Failed: $failLabel" "WARNING"
                    Write-Host "  - Failed: $failLabel" -ForegroundColor Yellow
                }
                25 {
                    Write-Log "  [USO] Scan reported an error event (Event ID 25)." "WARNING"
                }
            }
        }
    }

    $script:usoFoundCount = 0
    $script:usoSawDcatZero = $false
    $script:usoFirstOtherZeroAt = $null
    $script:usoSawActivity = $false
    $script:usoLastEventAt = Get-Date
    $script:usoScanDetectedAt = $null

    # Phase A: Wait for interactive scan result
    while ((Get-Date) -lt $scanDeadline) {
        Start-Sleep -Seconds 3
        & $IngestEvents

        if ($script:usoFoundCount -gt 0 -or $script:usoSawActivity) {
            break
        }

        $elapsed = ((Get-Date) - $since).TotalSeconds
        if ($script:usoSawDcatZero -and $elapsed -ge 15) {
            break
        }
        if ($script:usoFirstOtherZeroAt -and (((Get-Date) - $script:usoFirstOtherZeroAt).TotalSeconds -ge 35)) {
            break
        }

        if (((Get-Date) - $lastHeartbeat).TotalSeconds -ge 15) {
            Write-Host "  ... waiting for Update Orchestrator scan ($([int]$elapsed)s)..." -ForegroundColor DarkGray
            $lastHeartbeat = Get-Date
        }
    }

    $foundCount = $script:usoFoundCount
    $foundNotAutoStarted = $false
    $timedOut = $false

    # Phase B: Monitor download & installation if updates were detected
    if ($foundCount -gt 0 -or $script:usoSawActivity) {
        $installDeadline = (Get-Date).AddMinutes($InstallTimeoutMinutes)
        $lastHeartbeat = Get-Date
        $allTerminalSince = $null
        $stagedPendingRebootSince = $null

        while ((Get-Date) -lt $installDeadline) {
            Start-Sleep -Seconds 5
            & $IngestEvents

            $tiActive = (@(Get-Process -Name "TiWorker" -ErrorAction SilentlyContinue).Count -gt 0)
            $rebootNow = $false
            try { $rebootNow = [bool](Test-IsServicingRebootPending).Pending } catch {}
            $inProgressCount = 0
            foreach ($st in $startedTitles.Values) {
                if ($st -in @("Downloading", "Downloaded", "Installing")) { $inProgressCount++ }
            }

            # Cumulative/flighting OS updates often do not log Event ID 19 until after reboot;
            # once CBS\RebootPending or WU\RebootRequired flips True and TiWorker finishes, staging is complete.
            if ($rebootNow -and (-not $rebootBefore) -and (-not $tiActive)) {
                if (-not $stagedPendingRebootSince) { $stagedPendingRebootSince = Get-Date }
                if (((Get-Date) - $stagedPendingRebootSince).TotalSeconds -ge 10) {
                    $promoted = 0
                    foreach ($kv in @($startedTitles.GetEnumerator())) {
                        if ($kv.Value -in @("Downloading", "Downloaded", "Installing")) {
                            if (-not $installedTitles.Contains($kv.Key)) {
                                $installedTitles.Add($kv.Key) | Out-Null
                            }
                            Write-Log "  [USO] Staged (Pending Restart): $($kv.Key)" "SUCCESS"
                            Write-Host "  - Staged (Pending Restart): $($kv.Key)" -ForegroundColor Green
                            $promoted++
                        }
                    }
                    if ($promoted -eq 0 -and $installedTitles.Count -eq 0) {
                        $installedTitles.Add("Windows Update (Pending Restart)") | Out-Null
                        Write-Log "  [USO] Update staged and awaiting restart (servicing reboot pending)." "SUCCESS"
                        Write-Host "  - Update staged and awaiting restart." -ForegroundColor Green
                    }
                    break
                }
            } else {
                $stagedPendingRebootSince = $null
            }

            if (-not $script:usoSawActivity) {
                if ($script:usoScanDetectedAt -and (((Get-Date) - $script:usoScanDetectedAt).TotalSeconds -ge 90) -and (-not $tiActive)) {
                    $foundNotAutoStarted = $true
                    break
                }
            } else {
                $hasTerminal = ($installedTitles.Count -gt 0 -or $failedTitles.Count -gt 0)
                if ($hasTerminal -and $inProgressCount -eq 0 -and (-not $tiActive)) {
                    if (-not $allTerminalSince) { $allTerminalSince = Get-Date }
                    if (((Get-Date) - $allTerminalSince).TotalSeconds -ge 10) {
                        break
                    }
                } else {
                    $allTerminalSince = $null
                }

                if ($hasTerminal -and (-not $tiActive) -and (((Get-Date) - $script:usoLastEventAt).TotalSeconds -ge 60)) {
                    break
                }
            }

            if (((Get-Date) - $lastHeartbeat).TotalSeconds -ge 20) {
                $mins = [Math]::Round(((Get-Date) - $since).TotalMinutes, 1)
                $stateHint = if ($tiActive) { "TrustedInstaller active" } elseif ($rebootNow -and (-not $rebootBefore)) { "finalizing pending restart" } elseif ($inProgressCount -gt 0) { "in progress" } else { "monitoring" }
                Write-Host "  ... Update Orchestrator still running ($stateHint, ${mins}m elapsed)..." -ForegroundColor DarkGray
                $lastHeartbeat = Get-Date
            }
        }

        if ((Get-Date) -ge $installDeadline) {
            $timedOut = $true
        }
    }

    $rebootAfter = $false
    try { $rebootAfter = [bool](Test-IsServicingRebootPending).Pending } catch {}
    $rebootRequired = ($rebootAfter -and (-not $rebootBefore)) -or ($rebootAfter -and $installedTitles.Count -gt 0)

    return [PSCustomObject]@{
        Supported           = $true
        FoundCount          = $foundCount
        InstalledTitles     = $installedTitles.ToArray()
        FailedTitles        = $failedTitles.ToArray()
        FoundNotAutoStarted = $foundNotAutoStarted
        RebootRequired      = $rebootRequired
        TimedOut            = $timedOut
        ErrorMessage        = ""
    }
}

function Test-IsWinSxsComponentError {
    param (
        [string]$HResultHex = ""
    )

    if ([string]::IsNullOrWhiteSpace($HResultHex)) { return $false }
    $norm = $HResultHex.Trim().ToUpperInvariant()
    return ($norm -in @(
        "0X800736B3", # ERROR_SXS_ASSEMBLY_MISSING / NOT_FOUND
        "0X80073712", # ERROR_SXS_COMPONENT_STORE_CORRUPT
        "0X80073701", # ERROR_SXS_ASSEMBLY_MISSING
        "0X800F081F", # CBS_E_SOURCE_MISSING
        "0X800F0984", # PSFX_E_MATCHING_BINARY_MISSING
        "0X800F0988", # PSFX_E_INVALID_DELTA_COMBINATION
        "0X800F0831"  # CBS_E_STORE_CORRUPTION
    ))
}

function Resolve-WindowsUpdatePostUsoOutcome {
    param (
        [string]$WuaHardFailError = "",
        [int]$WuaInstalledCount   = 0,
        [int]$WuaFailedCount      = 0,
        [int]$UsoInstalledCount   = 0
    )

    if ([string]::IsNullOrWhiteSpace($WuaHardFailError)) {
        return [PSCustomObject]@{
            Action  = "None"
            Message = ""
        }
    }

    $totalInstalled = $WuaInstalledCount + $UsoInstalledCount
    if ($totalInstalled -gt 0) {
        return [PSCustomObject]@{
            Action  = "DowngradeToWarning"
            Message = "Windows Update finished with partial recovery ($totalInstalled update(s) installed/staged across WUA + Update Orchestrator; $WuaFailedCount WUA package(s) failed)."
        }
    }

    return [PSCustomObject]@{
        Action  = "ThrowFailed"
        Message = $WuaHardFailError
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
    param ([int]$TimeoutSeconds = 60)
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
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $timedOut = $false
    $stdout = ""
    $stderr = ""
    $exitCode = -1

    try {
        while (-not $proc.WaitForExit(500)) {
            if ($sw.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
                $timedOut = $true
                try { $proc.Kill() } catch {}
                break
            }
        }
        if (-not $timedOut) {
            $stdout = if ($stdoutTask.Wait(5000)) { $stdoutTask.GetAwaiter().GetResult() } else { "" }
            $stderr = if ($stderrTask.Wait(5000)) { $stderrTask.GetAwaiter().GetResult() } else { "" }
            $exitCode = [int]$proc.ExitCode
        }
    } finally {
        $sw.Stop()
        try { if (-not $proc.HasExited) { $proc.Kill() } } catch {}
        $proc.Dispose()
    }

    if ($timedOut) {
        return [PSCustomObject]@{
            State     = "Unknown"
            ExitCode  = -1
            RawOutput = ""
            StdErr    = "dism.exe /CheckHealth timed out after $TimeoutSeconds seconds."
        }
    }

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
        [string]$ImagePath,
        [int]$TimeoutSeconds = 60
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
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $timedOut = $false
    $stdout = ""
    $stderr = ""
    $exitCode = -1

    try {
        while (-not $proc.WaitForExit(500)) {
            if ($sw.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
                $timedOut = $true
                try { $proc.Kill() } catch {}
                break
            }
        }
        if (-not $timedOut) {
            $stdout = if ($stdoutTask.Wait(5000)) { $stdoutTask.GetAwaiter().GetResult() } else { "" }
            $stderr = if ($stderrTask.Wait(5000)) { $stderrTask.GetAwaiter().GetResult() } else { "" }
            $exitCode = [int]$proc.ExitCode
        }
    } finally {
        $sw.Stop()
        try { if (-not $proc.HasExited) { $proc.Kill() } } catch {}
        $proc.Dispose()
    }

    if ($timedOut) {
        throw "dism.exe /Get-WimInfo timed out after $TimeoutSeconds seconds."
    }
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

function Get-LocalizedYesChar {
    param (
        [string]$TwoLetterIso = ([System.Globalization.CultureInfo]::InstalledUICulture.TwoLetterISOLanguageName)
    )

    if ([string]::IsNullOrWhiteSpace($TwoLetterIso)) { return "Y" }
    switch ($TwoLetterIso.ToLowerInvariant()) {
        { $_ -in @("da", "de", "nl", "nb", "nn", "no", "sv") } { return "J" }
        "fr" { return "O" }
        { $_ -in @("es", "it", "pt") } { return "S" }
        "pl" { return "T" }
        default { return "Y" }
    }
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

function Resolve-DefenderMpCmdRunPath {
    # Locate newest valid MpCmdRun.exe (ignoring non-version folders like CurrentVersion unless MpCmdRun.exe exists inside)
    $mpCmdCandidates = @()
    if ($env:ProgramData) {
        $platformDir = Join-Path -Path $env:ProgramData -ChildPath "Microsoft\Windows Defender\Platform"
        if (Test-Path -LiteralPath $platformDir) {
            $validPlats = @(Get-ChildItem -LiteralPath $platformDir -Directory -ErrorAction SilentlyContinue |
                Where-Object { Test-Path -LiteralPath (Join-Path -Path $_.FullName -ChildPath "MpCmdRun.exe") } |
                Sort-Object LastWriteTime -Descending)
            foreach ($plat in $validPlats) {
                $mpCmdCandidates += (Join-Path -Path $plat.FullName -ChildPath "MpCmdRun.exe")
            }
        }
    }
    if ($env:ProgramFiles) {
        $inboxMpCmd = Join-Path -Path $env:ProgramFiles -ChildPath "Windows Defender\MpCmdRun.exe"
        if (Test-Path -LiteralPath $inboxMpCmd) {
            $mpCmdCandidates += $inboxMpCmd
        }
    }
    return ($mpCmdCandidates | Select-Object -First 1)
}

function Get-DefenderStatusSafe {
    $winDefSvc = Get-Service -Name "WinDefend" -ErrorAction SilentlyContinue
    if (-not $winDefSvc -or $winDefSvc.StartType -eq "Disabled" -or $winDefSvc.Status -ne "Running") {
        return [PSCustomObject]@{
            ServiceRunning = $false
            Status         = $null
            ErrorMessage   = "Microsoft Defender Antivirus service (WinDefend) is disabled or not running."
        }
    }

    $mpStatus = $null
    $lastErr = ""
    try {
        $mpStatus = Get-CimInstance -Namespace "ROOT/Microsoft/Windows/Defender" -ClassName "MSFT_MpComputerStatus" -ErrorAction Stop | Select-Object -First 1
    } catch {
        $lastErr = $_.Exception.Message
        try {
            if (Get-Command Get-MpComputerStatus -ErrorAction SilentlyContinue) {
                $mpStatus = Get-MpComputerStatus -ErrorAction Stop
                $lastErr = ""
            }
        } catch {
            $lastErr = $_.Exception.Message
        }
    }

    return [PSCustomObject]@{
        ServiceRunning = $true
        Status         = $mpStatus
        ErrorMessage   = $lastErr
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
            try { if (-not $proc.HasExited) { $proc.Kill() } } catch {}
            $proc.Dispose()
        }
    }

    $mpCmdExe = Resolve-DefenderMpCmdRunPath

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

function Invoke-DefenderQuickScanWithTimeout {
    param (
        [int]$TimeoutSeconds = 900
    )

    $defState = Get-DefenderStatusSafe
    if (-not $defState.ServiceRunning) {
        return [PSCustomObject]@{
            Status     = "Skipped"
            Message    = "Microsoft Defender Antivirus service (WinDefend) is disabled or not running (a third-party antivirus may be active)."
            Detections = @()
        }
    }

    $mpStatus = $defState.Status

    if ($mpStatus) {
        if (($mpStatus.AntivirusEnabled -eq $false) -or ($mpStatus.AMServiceEnabled -eq $false)) {
            return [PSCustomObject]@{
                Status     = "Skipped"
                Message    = "Microsoft Defender Antivirus is turned off (a third-party antivirus may be active)."
                Detections = @()
            }
        }
        $runMode = if ($mpStatus.AMRunningMode) { ([string]$mpStatus.AMRunningMode).Trim() } else { "" }
        if ($runMode -and ($runMode -match '^(?i)(Passive|EDR Block|Disabled|SxS Passive)')) {
            return [PSCustomObject]@{
                Status     = "Skipped"
                Message    = "Microsoft Defender is in '$runMode' mode alongside a third-party antivirus."
                Detections = @()
            }
        }
    }

    $mpCmdExe = Resolve-DefenderMpCmdRunPath
    $scanExe  = $null
    $scanArgs = $null
    $method   = ""

    if ($mpCmdExe) {
        $scanExe  = $mpCmdExe
        $scanArgs = "-Scan -ScanType 1"
        $method   = "MpCmdRun.exe"
    } else {
        $ps51Exe  = Join-Path -Path $env:SystemRoot -ChildPath "System32\WindowsPowerShell\v1.0\powershell.exe"
        $scanExe  = if (Test-Path -LiteralPath $ps51Exe) { $ps51Exe } else { "powershell.exe" }
        $scanArgs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command `"Start-MpScan -ScanType QuickScan -ErrorAction Stop`""
        $method   = "Start-MpScan"
    }

    $scanStart = Get-Date
    Write-Host " -> Tip: Press [S] at any time to skip the Microsoft Defender Quick Scan and continue unattended." -ForegroundColor Gray
    Clear-ConsoleInputBuffer

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $scanExe
    $psi.Arguments = $scanArgs
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $proc.Start() | Out-Null

    $outTask     = $proc.StandardOutput.ReadToEndAsync()
    $errTask     = $proc.StandardError.ReadToEndAsync()
    $sw          = [System.Diagnostics.Stopwatch]::StartNew()
    $nextBeatSec = 15
    $timedOut    = $false
    $userSkipped = $false
    $exitCode    = 0
    $outText     = ""
    $errText     = ""

    try {
        while (-not $proc.WaitForExit(500)) {
            try {
                while ([Console]::KeyAvailable) {
                    $k = [Console]::ReadKey($true)
                    if ($k.Key -eq [ConsoleKey]::S) {
                        $userSkipped = $true
                        break
                    }
                }
            } catch {}

            if ($userSkipped) {
                try { $proc.Kill() } catch {}
                break
            }

            if ($sw.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
                $timedOut = $true
                try { $proc.Kill() } catch {}
                break
            }

            if ($sw.Elapsed.TotalSeconds -ge $nextBeatSec) {
                Write-Host (" -> Microsoft Defender Quick Scan running ({0:mm\:ss} elapsed; press [S] to skip)..." -f $sw.Elapsed) -ForegroundColor Gray
                $nextBeatSec += 15
            }
        }

        if ((-not $userSkipped) -and (-not $timedOut)) {
            $outText  = $outTask.GetAwaiter().GetResult()
            $errText  = $errTask.GetAwaiter().GetResult()
            $exitCode = [int]$proc.ExitCode
        }
    } finally {
        $sw.Stop()
        try { if (-not $proc.HasExited) { $proc.Kill() } } catch {}
        $proc.Dispose()
    }

    if ($userSkipped) {
        return [PSCustomObject]@{
            Status     = "Skipped"
            Message    = "User pressed [S] to skip Microsoft Defender Quick Scan."
            Detections = @()
        }
    }

    if ($timedOut) {
        $mins = [int][Math]::Round($TimeoutSeconds / 60.0)
        return [PSCustomObject]@{
            Status     = "Warning"
            Message    = "Microsoft Defender Quick Scan timed out after $mins minutes and was terminated."
            Detections = @()
        }
    }

    # Inspect MSFT_MpThreatDetection for any threats detected during this scan window
    $detectedSummaries = @()
    try {
        $rawThreats = @()
        try {
            $rawThreats = @(Get-CimInstance -Namespace "ROOT/Microsoft/Windows/Defender" -ClassName "MSFT_MpThreatDetection" -ErrorAction Stop)
        } catch {
            if (Get-Command Get-MpThreatDetection -ErrorAction SilentlyContinue) {
                $rawThreats = @(Get-MpThreatDetection -ErrorAction SilentlyContinue)
            }
        }

        $threatNameMap = @{}
        if ($rawThreats.Count -gt 0) {
            try {
                foreach ($mt in @(Get-CimInstance -Namespace "ROOT/Microsoft/Windows/Defender" -ClassName "MSFT_MpThreat" -ErrorAction SilentlyContinue)) {
                    if ($null -ne $mt.ThreatID -and $mt.ThreatName) {
                        $threatNameMap["$($mt.ThreatID)"] = [string]$mt.ThreatName
                    }
                }
            } catch {}
        }

        $windowStart = $scanStart.AddSeconds(-5)
        foreach ($td in $rawThreats) {
            $detTime = ConvertFrom-SystemRestoreCreationTime -RawCreationTime $td.InitialDetectionTime
            if ($null -eq $detTime) {
                $detTime = ConvertFrom-SystemRestoreCreationTime -RawCreationTime $td.LastThreatStatusChangeTime
            }
            if ($null -ne $detTime -and $detTime -ge $windowStart) {
                $tidStr = "$($td.ThreatID)"
                $tName  = if ($threatNameMap.ContainsKey($tidStr)) { $threatNameMap[$tidStr] } else { "ThreatID $tidStr" }
                $resArr = @($td.Resources | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
                $resInfo = if ($resArr.Count -gt 0) { " [$($resArr[0])]" } else { "" }
                $detectedSummaries += "$tName$resInfo"
            }
        }
    } catch {}

    if ($detectedSummaries.Count -gt 0 -or $exitCode -eq 2) {
        $detText = if ($detectedSummaries.Count -gt 0) { ($detectedSummaries -join "; ") } else { "MpCmdRun exit code 2" }
        return [PSCustomObject]@{
            Status     = "Warning"
            Message    = "Microsoft Defender Quick Scan flagged threat detection(s): $detText. Review Windows Security -> Protection history."
            Detections = $detectedSummaries
        }
    }

    if ($exitCode -ne 0) {
        $detail = ((($outText + " " + $errText) -replace "(\r?\n)+", " ").Trim())
        $suffix = if ($detail) { " ($detail)" } else { "" }
        return [PSCustomObject]@{
            Status     = "Warning"
            Message    = "Microsoft Defender Quick Scan ($method) exited with code $exitCode$suffix"
            Detections = @()
        }
    }

    return [PSCustomObject]@{
        Status     = "Success"
        Message    = "Microsoft Defender Quick Scan completed cleanly via $method (0 threats detected)."
        Detections = @()
    }
}

function Evaluate-PhysicalDriveHealth {
    param (
        [string]$FriendlyName = "Disk",
        [string]$BusType = "Unknown",
        [string]$MediaType = "Unspecified",
        [string]$HealthStatus = "Healthy",
        [string]$OperationalStatus = "OK",
        [Nullable[bool]]$PredictFailure = $null,
        [Nullable[int]]$Wear = $null,
        [Nullable[int]]$Temperature = $null,
        [Nullable[int64]]$ReadErrorsUncorrected = $null,
        [Nullable[int64]]$WriteErrorsUncorrected = $null,
        [bool]$IsVirtual = $false
    )

    $normHealth = switch ($HealthStatus.Trim()) {
        "0" { "Healthy" }
        "1" { "Warning" }
        "2" { "Unhealthy" }
        "5" { "Unknown" }
        default { if ($HealthStatus) { $HealthStatus.Trim() } else { "Unknown" } }
    }

    $opTokens = @($OperationalStatus -split ',' | ForEach-Object {
        $tok = $_.Trim()
        if ($tok -eq "2") { "OK" } else { $tok }
    } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $normOp = if ($opTokens.Count -gt 0) { $opTokens -join ", " } else { "Unknown" }
    $opHealthy = ($opTokens.Count -gt 0) -and (@($opTokens | Where-Object { $_ -notmatch '^(?i)(OK|Online)$' }).Count -eq 0)

    $issues = New-Object System.Collections.Generic.List[string]
    if ($normHealth -ine "Healthy") {
        $issues.Add("HealthStatus=$normHealth") | Out-Null
    }
    if (-not $opHealthy) {
        $issues.Add("OperationalStatus=$normOp") | Out-Null
    }

    $validTemp = ($null -ne $Temperature -and [int]$Temperature -gt 0 -and [int]$Temperature -lt 200)
    $validWear = ($null -ne $Wear -and [int]$Wear -ge 0 -and [int]$Wear -le 250)
    $readUnc   = if ($null -ne $ReadErrorsUncorrected -and [int64]$ReadErrorsUncorrected -gt 0) { [int64]$ReadErrorsUncorrected } else { [int64]0 }
    $writeUnc  = if ($null -ne $WriteErrorsUncorrected -and [int64]$WriteErrorsUncorrected -gt 0) { [int64]$WriteErrorsUncorrected } else { [int64]0 }
    $totalUnc  = $readUnc + $writeUnc

    if (-not $IsVirtual) {
        if ($PredictFailure -eq $true) {
            $issues.Add("SMART PredictFailure=True") | Out-Null
        }
        if ($validWear -and [int]$Wear -ge 90) {
            $issues.Add("SSD Wear=$([int]$Wear)% (>=90% endurance used)") | Out-Null
        }
        if ($validTemp -and [int]$Temperature -ge 75) {
            $issues.Add("Temperature=$([int]$Temperature)C (>=75C)") | Out-Null
        }
        if ($totalUnc -gt 0) {
            $issues.Add("UncorrectedErrors=$totalUnc (Read=$readUnc, Write=$writeUnc)") | Out-Null
        }
    }

    $tempLabel = if ($validTemp) { "$([int]$Temperature)C" } else { "n/a" }
    $wearLabel = if ($validWear) { "$([int]$Wear)%" } else { "n/a" }
    $summary = if ($IsVirtual) {
        "$FriendlyName [Virtual Disk]: Health=$normHealth, Status=$normOp"
    } else {
        "$FriendlyName [$BusType $MediaType]: Health=$normHealth, Status=$normOp, Temp=$tempLabel, Wear=$wearLabel, UncorrectedErrors=$totalUnc"
    }

    return [PSCustomObject]@{
        FriendlyName = $FriendlyName
        BusType      = $BusType
        MediaType    = $MediaType
        HealthStatus = $normHealth
        IsVirtual    = $IsVirtual
        IsWarning    = ($issues.Count -gt 0)
        Issues       = $issues.ToArray()
        Summary      = $summary
    }
}

function Get-PhysicalDriveSmartReport {
    $externalBuses = @("USB", "SD", "MMC", "1394")
    $rawDisks = @()
    $usedCimFallback = $false

    try {
        $rawDisks = @(Get-PhysicalDisk -ErrorAction Stop)
    } catch {
        try {
            $rawDisks = @(Get-CimInstance -Namespace "ROOT/Microsoft/Windows/Storage" -ClassName "MSFT_PhysicalDisk" -ErrorAction Stop)
            $usedCimFallback = $true
        } catch {}
    }

    # Map DeviceId -> PredictFailure from root/wmi:MSStorageDriver_FailurePredictStatus via Win32_DiskDrive.PNPDeviceID
    $predictMap = @{}
    $unmappedPredictFailure = $false
    try {
        $wmiPredict = @(Get-CimInstance -Namespace "root/wmi" -ClassName "MSStorageDriver_FailurePredictStatus" -ErrorAction SilentlyContinue)
        if ($wmiPredict.Count -gt 0) {
            $diskDrives = @(Get-CimInstance -ClassName Win32_DiskDrive -ErrorAction SilentlyContinue)
            foreach ($fp in $wmiPredict) {
                $inst = if ($fp.InstanceName) { [string]$fp.InstanceName } else { "" }
                $matched = $false
                foreach ($dd in $diskDrives) {
                    if ($dd.PNPDeviceID -and $inst.StartsWith([string]$dd.PNPDeviceID, [System.StringComparison]::OrdinalIgnoreCase)) {
                        $predictMap["$($dd.Index)"] = [bool]$fp.PredictFailure
                        $matched = $true
                        break
                    }
                }
                if ((-not $matched) -and ($fp.PredictFailure -eq $true)) {
                    $unmappedPredictFailure = $true
                }
            }
        }
    } catch {}

    $physicalEvaluations = @()
    $virtualEvaluations  = @()
    $skippedExternal     = @()

    foreach ($pd in $rawDisks) {
        $devId = if ($null -ne $pd.DeviceId) { "$($pd.DeviceId)" } else { "" }
        $name  = if ($pd.FriendlyName) { ([string]$pd.FriendlyName).Trim() } else { "Disk $devId" }

        $busStr = if ($null -ne $pd.BusType) {
            switch ("$($pd.BusType)".Trim()) {
                "4"  { "1394" }
                "7"  { "USB" }
                "8"  { "RAID" }
                "10" { "SAS" }
                "11" { "SATA" }
                "12" { "SD" }
                "13" { "MMC" }
                "14" { "Virtual" }
                "15" { "File Backed Virtual" }
                "16" { "Storage Spaces" }
                "17" { "NVMe" }
                "18" { "SCM" }
                default { "$($pd.BusType)".Trim() }
            }
        } else { "Unknown" }

        if ($externalBuses -contains $busStr) {
            $skippedExternal += "$name ($busStr)"
            continue
        }

        $mediaStr = if ($null -ne $pd.MediaType) {
            switch ("$($pd.MediaType)".Trim()) {
                "0" { "Unspecified" }
                "3" { "HDD" }
                "4" { "SSD" }
                "5" { "SCM" }
                default { "$($pd.MediaType)".Trim() }
            }
        } else { "Unspecified" }

        $healthStr = if ($null -ne $pd.HealthStatus) { "$($pd.HealthStatus)" } else { "Unknown" }
        $opStr     = if ($null -ne $pd.OperationalStatus) { (@($pd.OperationalStatus) -join ", ") } else { "Unknown" }
        $isVirt    = ($busStr -in @("File Backed Virtual", "Virtual", "Storage Spaces")) -or ($name -match '(?i)Virtual Disk')

        $wearVal  = $null
        $tempVal  = $null
        $readUnc  = $null
        $writeUnc = $null

        if (-not $isVirt) {
            $rel = $null
            if ((-not $usedCimFallback) -and (Get-Command Get-StorageReliabilityCounter -ErrorAction SilentlyContinue)) {
                try { $rel = $pd | Get-StorageReliabilityCounter -ErrorAction SilentlyContinue | Select-Object -First 1 } catch {}
            }
            if (-not $rel -and $devId -match '^\d+$') {
                try {
                    $allRel = @(Get-CimInstance -Namespace "ROOT/Microsoft/Windows/Storage" -ClassName "MSFT_StorageReliabilityCounter" -ErrorAction SilentlyContinue)
                    foreach ($rc in $allRel) {
                        if ($rc.DeviceId -and "$($rc.DeviceId)" -match "(^|\D)$devId$") {
                            $rel = $rc
                            break
                        }
                    }
                } catch {}
            }
            if ($rel) {
                if ($null -ne $rel.Wear)                   { try { $wearVal  = [int]$rel.Wear } catch {} }
                if ($null -ne $rel.Temperature)            { try { $tempVal  = [int]$rel.Temperature } catch {} }
                if ($null -ne $rel.ReadErrorsUncorrected)  { try { $readUnc  = [int64]$rel.ReadErrorsUncorrected } catch {} }
                if ($null -ne $rel.WriteErrorsUncorrected) { try { $writeUnc = [int64]$rel.WriteErrorsUncorrected } catch {} }
            }
        }

        $predVal = $null
        if ($devId -and $predictMap.ContainsKey($devId)) {
            $predVal = [bool]$predictMap[$devId]
        }

        $eval = Evaluate-PhysicalDriveHealth `
            -FriendlyName $name `
            -BusType $busStr `
            -MediaType $mediaStr `
            -HealthStatus $healthStr `
            -OperationalStatus $opStr `
            -PredictFailure $predVal `
            -Wear $wearVal `
            -Temperature $tempVal `
            -ReadErrorsUncorrected $readUnc `
            -WriteErrorsUncorrected $writeUnc `
            -IsVirtual $isVirt

        if ($isVirt) {
            $virtualEvaluations += $eval
        } else {
            $physicalEvaluations += $eval
        }
    }

    return [PSCustomObject]@{
        PhysicalDrives         = @($physicalEvaluations)
        VirtualDrives          = @($virtualEvaluations)
        SkippedExternal        = @($skippedExternal)
        UnmappedPredictFailure = $unmappedPredictFailure
    }
}

function Get-PnpErrorCodeDescription {
    param ([int]$ErrorCode)

    switch ($ErrorCode) {
        1  { return "Device is not configured correctly" }
        3  { return "Driver may be corrupted or system is low on memory" }
        10 { return "Device cannot start" }
        12 { return "Not enough free hardware resources" }
        14 { return "Device requires a computer restart" }
        16 { return "Windows cannot identify all device resources" }
        18 { return "Reinstall the drivers for this device" }
        19 { return "Device registry configuration is incomplete or damaged" }
        21 { return "Windows is removing this device" }
        22 { return "Device is disabled" }
        24 { return "Device is not present or not working properly" }
        28 { return "Drivers for this device are not installed" }
        29 { return "Device is disabled in system firmware/BIOS" }
        31 { return "Device is not working properly (driver load failed)" }
        32 { return "Driver service for this device has been disabled" }
        33 { return "Cannot determine required hardware resources" }
        37 { return "Windows cannot initialize the device driver" }
        38 { return "Cannot load driver (previous driver instance still in memory)" }
        39 { return "Device driver is corrupted or missing" }
        40 { return "Cannot access hardware (service key info missing)" }
        41 { return "Driver loaded but hardware device was not found" }
        42 { return "Duplicate device detected on bus" }
        43 { return "Device reported hardware problems and was stopped" }
        44 { return "Application or service shut down this hardware device" }
        45 { return "Hardware device is currently not connected" }
        47 { return "Device has been prepared for safe ejection" }
        48 { return "Driver blocked due to known Windows compatibility issues" }
        52 { return "Windows cannot verify the digital signature for the drivers" }
        56 { return "Windows is still setting up class configuration" }
        default { return "PnP error code $ErrorCode" }
    }
}

function Classify-PnpDeviceErrors {
    param (
        [object[]]$Devices = @()
    )

    $disabledDevices     = New-Object System.Collections.Generic.List[object]
    $rebootDevices       = New-Object System.Collections.Generic.List[object]
    $faultDevices        = New-Object System.Collections.Generic.List[object]
    $ignoredPhantomCount = 0

    foreach ($dev in @($Devices)) {
        if (-not $dev -or $null -eq $dev.ConfigManagerErrorCode) { continue }
        $code = [int]$dev.ConfigManagerErrorCode
        if ($code -eq 0) { continue }
        if ($code -eq 45) {
            $ignoredPhantomCount++
            continue
        }

        $devName  = if (-not [string]::IsNullOrWhiteSpace($dev.Name)) { ([string]$dev.Name).Trim() } elseif ($dev.DeviceID) { [string]$dev.DeviceID } else { "Unknown PnP Device" }
        $devClass = if (-not [string]::IsNullOrWhiteSpace($dev.PNPClass)) { ([string]$dev.PNPClass).Trim() } else { "General" }
        $desc     = Get-PnpErrorCodeDescription -ErrorCode $code

        $item = [PSCustomObject]@{
            Name        = $devName
            PNPClass    = $devClass
            DeviceID    = if ($dev.DeviceID) { [string]$dev.DeviceID } else { "" }
            ErrorCode   = $code
            Description = $desc
            Summary     = "$devName [$devClass] (Code ${code}: $desc)"
        }

        if ($code -eq 22) {
            $disabledDevices.Add($item) | Out-Null
        } elseif ($code -eq 14) {
            $rebootDevices.Add($item) | Out-Null
        } else {
            $faultDevices.Add($item) | Out-Null
        }
    }

    return [PSCustomObject]@{
        DisabledDevices     = $disabledDevices.ToArray()
        RebootDevices       = $rebootDevices.ToArray()
        FaultDevices        = $faultDevices.ToArray()
        IgnoredPhantomCount = $ignoredPhantomCount
        NeedsReboot         = ($rebootDevices.Count -gt 0)
        HasWarnings         = (($rebootDevices.Count + $faultDevices.Count) -gt 0)
    }
}

function Evaluate-WinmgmtVerifyResult {
    param (
        [bool]$TimedOut,
        [int]$ExitCode,
        [string]$OutputText = "",
        [string[]]$NamespaceProbeErrors = @()
    )

    $cleanOut = if ($OutputText) { (($OutputText -replace "(\r?\n)+", " ").Trim()) } else { "" }
    $probeErrs = @($NamespaceProbeErrors | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })

    if ($probeErrs.Count -gt 0) {
        return [PSCustomObject]@{
            IsConsistent = $false
            NeedsSalvage = $true
            HasWarning   = $true
            Reason       = "WMI namespace probe failure: $($probeErrs -join '; ')"
        }
    }

    if ($TimedOut) {
        return [PSCustomObject]@{
            IsConsistent = $true
            NeedsSalvage = $false
            HasWarning   = $true
            Reason       = "winmgmt.exe /verifyrepository timed out after 30s (functional CIM probes succeeded)."
        }
    }

    $outputFlagsInconsistent = ($cleanOut -match '(?i)\b(inconsistent|inkonsistent|corrupt)\b')
    if ($ExitCode -ne 0 -or $outputFlagsInconsistent) {
        $detail = if ($cleanOut) { "$cleanOut (exit $ExitCode)" } else { "winmgmt /verifyrepository exit code $ExitCode" }
        return [PSCustomObject]@{
            IsConsistent = $false
            NeedsSalvage = $true
            HasWarning   = $true
            Reason       = "WMI repository reported inconsistent: $detail"
        }
    }

    return [PSCustomObject]@{
        IsConsistent = $true
        NeedsSalvage = $false
        HasWarning   = $false
        Reason       = if ($cleanOut) { $cleanOut } else { "WMI repository is consistent" }
    }
}

function Invoke-WinmgmtCommandWithTimeout {
    param (
        [Parameter(Mandatory = $true)]
        [string]$Arguments,
        [int]$TimeoutSeconds = 30,
        [string]$HeartbeatLabel = "WMI check"
    )

    $winmgmtExe = Join-Path -Path $env:SystemRoot -ChildPath "System32\wbem\winmgmt.exe"
    if (-not (Test-Path -LiteralPath $winmgmtExe)) { $winmgmtExe = "winmgmt.exe" }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $winmgmtExe
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $proc.Start() | Out-Null

    $outTask  = $proc.StandardOutput.ReadToEndAsync()
    $errTask  = $proc.StandardError.ReadToEndAsync()
    $sw       = [System.Diagnostics.Stopwatch]::StartNew()
    $nextBeat = 15
    $timedOut = $false

    try {
        while (-not $proc.WaitForExit(1000)) {
            if ($sw.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
                $timedOut = $true
                try { $proc.Kill() } catch {}
                break
            }
            if ($sw.Elapsed.TotalSeconds -ge $nextBeat) {
                Write-Host (" -> Still running {0} ({1}s elapsed)..." -f $HeartbeatLabel, [int]$sw.Elapsed.TotalSeconds) -ForegroundColor Gray
                $nextBeat += 15
            }
        }
        if ($timedOut) {
            return [PSCustomObject]@{ TimedOut = $true; ExitCode = -1; Output = "" }
        }
        $combined = (($outTask.GetAwaiter().GetResult() + "`n" + $errTask.GetAwaiter().GetResult()) -replace "(\r?\n)+", " ").Trim()
        return [PSCustomObject]@{ TimedOut = $false; ExitCode = [int]$proc.ExitCode; Output = $combined }
    } finally {
        $sw.Stop()
        $proc.Dispose()
    }
}

function Test-WmiRepositoryAndCoreServices {
    $probeTargets = @(
        [PSCustomObject]@{ Namespace = "root/cimv2";                     ClassName = "Win32_OperatingSystem"; Mandatory = $true }
        [PSCustomObject]@{ Namespace = "root/default";                   ClassName = "__NAMESPACE";           Mandatory = $true }
        [PSCustomObject]@{ Namespace = "ROOT/Microsoft/Windows/Storage"; ClassName = "__NAMESPACE";           Mandatory = $true }
        [PSCustomObject]@{ Namespace = "root/SecurityCenter2";           ClassName = "__NAMESPACE";           Mandatory = $false }
    )

    $probeErrors = @()
    foreach ($pt in $probeTargets) {
        try {
            $null = @(Get-CimInstance -Namespace $pt.Namespace -ClassName $pt.ClassName -ErrorAction Stop | Select-Object -First 1)
        } catch {
            $msg = $_.Exception.Message
            $hr  = if ($_.Exception.HResult) { "0x$(([int]$_.Exception.HResult).ToString('X8'))" } else { "" }
            $isCorruptHr = ($hr -in @("0x80041002", "0x8004100E", "0x80041010", "0x8007054E")) -or ($msg -match '0x80041002|0x8004100E|0x80041010|0x8007054E')
            if ($pt.Mandatory -or $isCorruptHr) {
                $probeErrors += "$($pt.Namespace):$($pt.ClassName) failed ($hr $msg)".Trim()
            }
        }
    }

    $verifyRaw  = Invoke-WinmgmtCommandWithTimeout -Arguments "/verifyrepository" -TimeoutSeconds 30 -HeartbeatLabel "winmgmt /verifyrepository"
    $wmiVerdict = Evaluate-WinmgmtVerifyResult -TimedOut $verifyRaw.TimedOut -ExitCode $verifyRaw.ExitCode -OutputText $verifyRaw.Output -NamespaceProbeErrors $probeErrors

    # Detect active 3rd-party firewall in SecurityCenter2 so disabled Windows Firewall (mpssvc) does not false-warn
    $thirdPartyFirewall = ""
    try {
        $fwProducts = @(Get-CimInstance -Namespace "root/SecurityCenter2" -ClassName "FirewallProduct" -ErrorAction SilentlyContinue)
        foreach ($fw in $fwProducts) {
            $fwName = if ($fw.displayName) { ([string]$fw.displayName).Trim() } else { "" }
            if ($fwName -and ($fwName -notmatch '(?i)Windows')) {
                $stateInt = if ($null -ne $fw.productState) { [int]$fw.productState } else { 0 }
                $isActive = (((($stateInt -shr 12) -band 0xF) -eq 1) -or ($stateInt -gt 0))
                if ($isActive) {
                    $thirdPartyFirewall = $fwName
                    break
                }
            }
        }
    } catch {}

    $coreServiceDefs = @(
        [PSCustomObject]@{ Name = "RpcSs";      Label = "Remote Procedure Call (RpcSs)";        AllowSelfHeal = $false }
        [PSCustomObject]@{ Name = "DcomLaunch"; Label = "DCOM Server Process Launcher";         AllowSelfHeal = $false }
        [PSCustomObject]@{ Name = "EventLog";   Label = "Windows Event Log (EventLog)";         AllowSelfHeal = $false }
        [PSCustomObject]@{ Name = "Winmgmt";    Label = "Windows Management Instrumentation";   AllowSelfHeal = $false }
        [PSCustomObject]@{ Name = "Schedule";   Label = "Task Scheduler (Schedule)";            AllowSelfHeal = $false }
        [PSCustomObject]@{ Name = "CryptSvc";   Label = "Cryptographic Services (CryptSvc)";    AllowSelfHeal = $true  }
        [PSCustomObject]@{ Name = "Dnscache";   Label = "DNS Client (Dnscache)";                AllowSelfHeal = $true  }
        [PSCustomObject]@{ Name = "mpssvc";     Label = "Windows Defender Firewall (mpssvc)";   AllowSelfHeal = $true  }
    )

    $serviceIssues = @()
    $serviceNotes  = @()
    $healedServices = @()
    $healthyCount  = 0

    foreach ($sd in $coreServiceDefs) {
        $svc = Get-Service -Name $sd.Name -ErrorAction SilentlyContinue
        if (-not $svc) {
            $serviceIssues += "$($sd.Label) service is missing"
            continue
        }

        if ($svc.Status -eq "Running") {
            $healthyCount++
            continue
        }

        if ($sd.Name -eq "mpssvc" -and (-not [string]::IsNullOrWhiteSpace($thirdPartyFirewall))) {
            $serviceNotes += "Windows Firewall (mpssvc) is $($svc.Status) (StartType=$($svc.StartType)) because third-party firewall '$thirdPartyFirewall' is active"
            $healthyCount++
            continue
        }

        if ($svc.StartType -eq "Disabled") {
            $serviceIssues += "$($sd.Label) is Disabled"
            continue
        }

        if ($sd.AllowSelfHeal) {
            try {
                Start-Service -Name $sd.Name -ErrorAction Stop
                $svc.Refresh()
                $svc.WaitForStatus("Running", [TimeSpan]::FromSeconds(10))
                $healedServices += $sd.Name
                $healthyCount++
                continue
            } catch {
                $serviceIssues += "$($sd.Label) is $($svc.Status) and could not be started ($($_.Exception.Message))"
                continue
            }
        }

        $serviceIssues += "$($sd.Label) is $($svc.Status) (StartType=$($svc.StartType))"
    }

    return [PSCustomObject]@{
        WmiConsistent  = $wmiVerdict.IsConsistent
        WmiNeedsSalvage = $wmiVerdict.NeedsSalvage
        WmiHasWarning  = $wmiVerdict.HasWarning
        WmiReason      = $wmiVerdict.Reason
        HealthyServices = $healthyCount
        TotalServices  = $coreServiceDefs.Count
        HealedServices = $healedServices
        ServiceIssues  = $serviceIssues
        ServiceNotes   = $serviceNotes
    }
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
        try {
            if ($sfcProc -and (-not $sfcProc.HasExited)) {
                $sfcProc.Kill()
                $null = $sfcProc.WaitForExit(5000)
            }
        } catch {}
    }

    try {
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
    } finally {
        try { if ($sfcProc) { $sfcProc.Dispose() } } catch {}
    }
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
            $wgProc = Start-Process -FilePath $WingetPath -ArgumentList $wgArgs -NoNewWindow -PassThru
            $wgSw = [System.Diagnostics.Stopwatch]::StartNew()
            $wgTimedOut = $false
            try {
                while (-not $wgProc.WaitForExit(1000)) {
                    if ($wgSw.Elapsed.TotalMinutes -ge 5) {
                        $wgTimedOut = $true
                        try { $wgProc.Kill() } catch {}
                        break
                    }
                }
                $wgCode = if ($wgTimedOut) { -1 } else { [int]$wgProc.ExitCode }
            } finally {
                $wgSw.Stop()
                try { if (-not $wgProc.HasExited) { $wgProc.Kill() } } catch {}
                try { $wgProc.Dispose() } catch {}
            }
            if ($wgTimedOut) {
                throw "Winget PowerShell 7 install timed out after 5 minutes."
            }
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

        $msiPattern  = "^PowerShell-.*-win-$([regex]::Escape($arch))\.msi$"
        $selectedTag = $null
        $msiName     = $null
        $msiUrl      = $null
        $msiSizeMb   = $null

        try {
            $releases = Invoke-RestMethod -Uri "https://api.github.com/repos/PowerShell/PowerShell/releases?per_page=10" -Headers $headers -TimeoutSec 30 -ErrorAction Stop
            foreach ($rel in $releases) {
                if ($rel.prerelease -or $rel.draft) { continue }
                $candidate = $rel.assets | Where-Object { $_.name -match $msiPattern } | Select-Object -First 1
                if ($candidate) {
                    $selectedTag = [string]$rel.tag_name
                    $msiName     = [string]$candidate.name
                    $msiUrl      = [string]$candidate.browser_download_url
                    $msiSizeMb   = $candidate.size / 1MB
                    break
                }
            }
        } catch {
            Write-Log "GitHub API lookup for PowerShell 7 failed ($($_.Exception.Message)); resolving latest release redirect URL..." "WARNING"
            Write-Host " -> GitHub API metadata unavailable (possible rate limit); resolving latest PowerShell release directly..." -ForegroundColor Yellow
            try {
                $req = [System.Net.HttpWebRequest]::Create("https://github.com/PowerShell/PowerShell/releases/latest")
                $req.AllowAutoRedirect = $false
                $req.Timeout = 30000
                $req.UserAgent = "WinDetox-Script"
                $resp = $req.GetResponse()
                try {
                    $loc = [string]$resp.Headers["Location"]
                } finally {
                    $resp.Close()
                }
                if ($loc -match '/releases/tag/(v?(\d+\.\d+\.\d+))$') {
                    $selectedTag = $Matches[1]
                    $verNum      = $Matches[2]
                    $msiName     = "PowerShell-$verNum-win-$arch.msi"
                    $msiUrl      = "https://github.com/PowerShell/PowerShell/releases/download/$selectedTag/$msiName"
                }
            } catch {}
        }

        if (-not $msiUrl) {
            throw "Could not resolve a stable PowerShell 7 MSI matching '$msiPattern' from GitHub releases."
        }

        $msiPath = Join-Path -Path $tempDir -ChildPath $msiName
        if ($null -ne $msiSizeMb) {
            Write-Host (" -> Downloading {0} ({1:N1} MB)..." -f $msiName, $msiSizeMb) -ForegroundColor Cyan
        } else {
            Write-Host " -> Downloading $msiName..." -ForegroundColor Cyan
        }
        Invoke-FileDownload -Uri $msiUrl -OutFile $msiPath -Headers $headers -TimeoutSec 180

        Write-Host " -> Installing PowerShell 7 ($selectedTag) silently via msiexec..." -ForegroundColor Cyan
        Write-Log "Installing PowerShell 7 MSI $msiName..." "INFO"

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
        Write-Log "PowerShell 7 installed successfully via GitHub MSI $selectedTag ($pwshExe)." "SUCCESS"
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
$VersionBadge   = if ($ScriptVersion -and $ScriptVersion -ne "dev") { " $ScriptVersion" } else { " (dev)" }
Set-ConsoleWindowTitle -Title "WinDetox$VersionBadge ($PsRuntimeLabel)"

Clear-Host
Write-Host "WinDetox$VersionBadge" -ForegroundColor Cyan -NoNewline
Write-Host " - Update & Maintenance Script for Windows 11" -ForegroundColor White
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
if ($Plan.SystemRestorePoint) { $SelectedList += "SystemRestorePoint" }
if ($Plan.TimeSyncUptime)     { $SelectedList += "TimeSyncUptime" }
if ($Plan.WindowsUpdate) {
    $wuOpts = @()
    if ($Plan.WuDrivers)       { $wuOpts += "+Drivers" } else { $wuOpts += "SoftwareOnly" }
    if ($Plan.WuLatestPreview) { $wuOpts += "+Latest" }
    $SelectedList += ("WindowsUpdate({0})" -f ($wuOpts -join ","))
}
if ($Plan.DefenderUpdates)    { $SelectedList += "DefenderUpdates" }
if ($Plan.StoreUpdates)       { $SelectedList += "StoreUpdates" }
if ($Plan.OfficeUpdates)      { $SelectedList += "OfficeUpdates" }
if ($Plan.WingetUpdates) {
    $wgOpts = @()
    if ($Plan.WingetMachine) { $wgOpts += "Machine" }
    if ($Plan.WingetUser)    { $wgOpts += "User" }
    if ($wgOpts.Count -gt 0) {
        $SelectedList += ("Winget({0})" -f ($wgOpts -join ","))
    }
}
if ($Plan.WslUpdate)          { $SelectedList += "WSLUpdate" }
if ($Plan.WslDistroPackages)  { $SelectedList += "WSLDistroPackages" }
if ($Plan.WinSxsCleanup)      { $SelectedList += "WinSxSCleanup" }
if ($Plan.DiskCleanup) {
    $dcOpts = @()
    if ($Plan.CleanRecycleBin)      { $dcOpts += "RecycleBin" }
    if ($Plan.CleanPreviousWindows) { $dcOpts += "PreviousWindows" }
    $dcDesc = if ($dcOpts.Count -gt 0) { "DiskCleanup(+$($dcOpts -join ','))" } else { "DiskCleanup(SafeBaseOnly)" }
    $SelectedList += $dcDesc
}
if ($Plan.TempCacheSweep)     { $SelectedList += "TempCacheSweep" }
if ($Plan.SpoolerBitsCleanup) { $SelectedList += "SpoolerBitsCleanup" }
if ($Plan.WslVhdxCompact)     { $SelectedList += "WSLVhdxCompact" }
if ($Plan.SsdRetrim)          { $SelectedList += "SSDRetrim" }
if ($Plan.WmiServicesCheck)   { $SelectedList += "WmiServicesCheck" }
if ($Plan.DriveSmartCheck)    { $SelectedList += "DriveSmartCheck" }
if ($Plan.DeviceManagerCheck) { $SelectedList += "DeviceManagerCheck" }
if ($Plan.DefenderQuickScan)  { $SelectedList += "DefenderQuickScan" }
if ($Plan.NtfsScan)           { $SelectedList += "NTFSScan" }
if ($Plan.DismCheck)          { $SelectedList += "DISM" }
if ($Plan.SfcScan)            { $SelectedList += "SFC" }

Write-Log ("Selected maintenance plan: {0}" -f ($SelectedList -join ", ")) "INFO"
Write-Host "Running selected tasks unattended: $($SelectedList -join ', ')" -ForegroundColor Cyan

# ===========================================================================
# PHASE 2: UNATTENDED EXECUTION
# ===========================================================================
$WakeLockActive = Enable-UnattendedWakeLock
if ($WakeLockActive) {
    Write-Log "System sleep prevention enabled for unattended run (SetThreadExecutionState)." "INFO"
}

# TASK 0A: PRE-RUN SYSTEM RESTORE POINT (BEFORE UPDATES & DRIVER CHANGES)
if ($Plan.SystemRestorePoint) {
Invoke-MaintenanceTask -TaskName "Pre-Run System Restore Point" -EstTime "0-15 Seconds" -Action {
    Write-Host "Checking System Protection state and 24-hour restore point throttle..." -ForegroundColor Cyan
    $rpOutcome = Invoke-PreRunSystemRestorePoint -Description "WinDetox Pre-Maintenance" -MinThrottleMinutes 1440 -MinFreeBytes 4GB
    switch ($rpOutcome.Status) {
        "Success" {
            Write-Log $rpOutcome.Message "SUCCESS"
            Write-Host " -> $($rpOutcome.Message)" -ForegroundColor Green
        }
        "Skipped" {
            Write-Log $rpOutcome.Message "INFO"
            Write-Host " -> Skipped: $($rpOutcome.Message)" -ForegroundColor Yellow
            $Global:CurrentTaskStatus = "Skipped"
        }
        default {
            Write-Log $rpOutcome.Message "WARNING"
            Write-Host " -> Warning: $($rpOutcome.Message)" -ForegroundColor Yellow
            $Global:CurrentTaskStatus = "Warning"
        }
    }
}
}

# TASK 0B: WINDOWS TIME SYNC & FAST-STARTUP KERNEL UPTIME CHECK
if ($Plan.TimeSyncUptime) {
Invoke-MaintenanceTask -TaskName "Windows Time & Uptime Check" -EstTime "1-5 Seconds" -Action {
    Write-Host "Synchronizing Windows clock (w32tm) and checking real kernel uptime..." -ForegroundColor Cyan

    $timeRes = Invoke-WindowsTimeSync -TimeoutSeconds 20
    if ($timeRes.Status -eq "Success") {
        Write-Log $timeRes.Message "SUCCESS"
        Write-Host " -> $($timeRes.Message)" -ForegroundColor Green
    } elseif ($timeRes.Status -eq "Skipped") {
        Write-Log $timeRes.Message "INFO"
        Write-Host " -> Time sync skipped: $($timeRes.Message)" -ForegroundColor Yellow
    } else {
        Write-Log $timeRes.Message "WARNING"
        Write-Host " -> Warning: $($timeRes.Message)" -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Warning"
    }

    $lastBootDt = $null
    try {
        $osInfo = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        $lastBootDt = $osInfo.LastBootUpTime
    } catch {
        Write-Log "Could not query Win32_OperatingSystem.LastBootUpTime: $($_.Exception.Message)" "WARNING"
    }

    $bootTypeVal = $null
    try {
        $bootEv = Get-WinEvent -FilterHashtable @{ LogName = "System"; ProviderName = "Microsoft-Windows-Kernel-Boot"; Id = 27 } -MaxEvents 1 -ErrorAction SilentlyContinue
        if ($bootEv -and $bootEv.Properties -and $bootEv.Properties.Count -ge 1) {
            $bootTypeVal = [int]$bootEv.Properties[0].Value
        }
    } catch {}

    $uptime = Get-KernelUptimeAssessment -LastBootUpTime $lastBootDt -ThresholdDays 14 -LastBootType $bootTypeVal
    if (-not $uptime.Available) {
        Write-Log "Kernel uptime could not be determined from Win32_OperatingSystem." "WARNING"
        Write-Host " -> Warning: Kernel uptime could not be determined." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Warning"
        return
    }

    $bootStr = ([datetime]$lastBootDt).ToString("yyyy-MM-dd HH:mm")
    if ($uptime.ExceedsThreshold) {
        $Global:RebootReasons += $uptime.RebootReason
        Write-Log ("Kernel uptime is {0} days (>= 14-day threshold; last full kernel boot: {1}, mode: {2}). Full Restart recommended." -f $uptime.UptimeDays, $bootStr, $uptime.BootModeLabel) "WARNING"
        Write-Host (" -> Warning: Kernel uptime is {0} days (last full restart: {1}, {2}). Windows Shutdown uses Fast Startup hibernation; a full Restart will be recommended after summary." -f $uptime.UptimeDays, $bootStr, $uptime.BootModeLabel) -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Warning"
    } else {
        Write-Log ("Kernel uptime is healthy: {0} days (last full kernel boot: {1}, mode: {2})." -f $uptime.UptimeDays, $bootStr, $uptime.BootModeLabel) "INFO"
        Write-Host (" -> Kernel uptime is healthy: {0} days (last full restart: {1}, {2})." -f $uptime.UptimeDays, $bootStr, $uptime.BootModeLabel) -ForegroundColor Green
    }
}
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

    # 3. If Windows Updates are currently paused, resume them immediately and leave them active
    $resumeRes = Resume-WindowsUpdatesIfPaused
    if ($resumeRes.WasPaused) {
        $untilHint = if ($resumeRes.PausedUntil) { " (was paused until $($resumeRes.PausedUntil.ToString('yyyy-MM-dd HH:mm')))" } else { "" }
        if ($resumeRes.Resumed) {
            Write-Log "Windows Updates were paused$untilHint; resumed automatically and left active." "INFO"
            Write-Host " -> Resumed paused Windows Updates$untilHint (kept active)." -ForegroundColor Cyan
        } else {
            Write-Log "Windows Updates are paused$untilHint and could not be resumed ($($resumeRes.ErrorMessage))." "WARNING"
            Write-Host " -> Skipped: Windows Updates are paused$untilHint and could not be resumed." -ForegroundColor Yellow
            $Global:CurrentTaskStatus = "Skipped"
            return
        }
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

    $wuaInstalledCount = 0
    $wuaFailedCount = 0
    $wuaRebootRequired = $false
    $wuaHardFailError = ""
    $sawWinSxsFailure = $false

    if ($SearchResult.Updates.Count -eq 0) {
        Write-Log "No new updates found via WUA COM." "INFO"
        if (-not $Plan.WuLatestPreview) {
            Write-Host " -> System is up to date." -ForegroundColor Green
            return
        }
    } else {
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
            Write-Log "No required updates queued via WUA COM ($SkippedOptionalDrivers optional driver(s) skipped)." "INFO"
            if (-not $Plan.WuLatestPreview) {
                Write-Host " -> System is up to date." -ForegroundColor Green
                return
            }
        } else {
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
                $wuaRebootRequired = $true
                $Global:RebootReasons += "Windows Update requires a reboot"
                Write-Log "Windows Update indicated a reboot is required." "WARNING"
            }

            $wuResultNames = @{ 0 = "NotStarted"; 1 = "InProgress"; 2 = "Succeeded"; 3 = "SucceededWithErrors"; 4 = "Failed"; 5 = "Aborted" }

            for ($i = 0; $i -lt $UpdatesToInstall.Count; $i++) {
                $itemRes = $Result.GetUpdateResult($i)
                $itemCode = [int]$itemRes.ResultCode
                $itemHrHex = "0x$(([int]$itemRes.HResult).ToString('X8'))"
                $itemLabel = if ($wuResultNames.ContainsKey($itemCode)) { $wuResultNames[$itemCode] } else { "Code $itemCode" }
                $uTitle = $QueuedTitles[$i]

                if ($itemCode -eq 2) {
                    $wuaInstalledCount++
                    Write-Log "  Installed: $uTitle" "SUCCESS"
                    if ($uTitle -match 'KB2267602') {
                        $Global:DefenderUpdatedByWu = $true
                    }
                } else {
                    $wuaFailedCount++
                    Write-Log "  Failed ($itemLabel, HResult: $itemHrHex): $uTitle" "WARNING"
                    Write-Host "  - Failed ($itemHrHex): $uTitle" -ForegroundColor Yellow
                    if (Test-IsWinSxsComponentError -HResultHex $itemHrHex) {
                        $sawWinSxsFailure = $true
                    }
                }
            }

            if ($sawWinSxsFailure) {
                $sxsHint = "WinSxS component store error detected (such as 0x800736B3); run WinDetox with 'DISM Image Check' and 'System File Checker' (GROUP: System Health) enabled to repair."
                Write-Log "  Hint: $sxsHint" "WARNING"
                Write-Host " -> Hint: $sxsHint" -ForegroundColor Yellow
            }

            if ($Result.ResultCode -eq 2) {
                $SuccessMsg = "Successfully installed $wuaInstalledCount update(s) via WUA COM."
                Write-Log $SuccessMsg "SUCCESS"
                Write-Host " -> $SuccessMsg" -ForegroundColor Green
            } elseif ($Result.ResultCode -eq 3) {
                $WarnMsg = "Windows Update completed with partial errors ($wuaInstalledCount succeeded, $wuaFailedCount failed)."
                Write-Log $WarnMsg "WARNING"
                Write-Host " -> Warning: $WarnMsg Check log for per-update HResults." -ForegroundColor Yellow
                $Global:CurrentTaskStatus = "Warning"
            } else {
                $wuaHardFailError = "Windows Update failed with Result Code $($Result.ResultCode) ($wuaInstalledCount succeeded, $wuaFailedCount failed)."
                if ($Plan.WuLatestPreview) {
                    Write-Log "$wuaHardFailError Proceeding to Update Orchestrator pass to check for superseding/latest updates..." "WARNING"
                    Write-Host " -> Warning: $wuaHardFailError Trying Update Orchestrator pass..." -ForegroundColor Yellow
                    $Global:CurrentTaskStatus = "Warning"
                } else {
                    throw $wuaHardFailError
                }
            }
        }
    }

    # 6. Optional pass: Opt into "Get the latest updates as soon as they're available" + UsoClient interactive scan
    $usoInstalledCount = 0
    if ($Plan.WuLatestPreview) {
        $ciRes = Enable-WindowsContinuousInnovation
        if ($ciRes.PolicyBlocked) {
            Write-Log "Continuous Innovation opt-in skipped: $($ciRes.Reason)." "INFO"
        } elseif ($ciRes.Enabled -and $ciRes.Changed) {
            Write-Log "Enabled Windows setting 'Get the latest updates as soon as they're available' (IsContinuousInnovationOptedIn=1)." "INFO"
            Write-Host " -> Enabled 'Get the latest updates as soon as they're available'." -ForegroundColor Cyan
        } elseif ($ciRes.Enabled) {
            Write-Log "Windows setting 'Get the latest updates as soon as they're available' is already active." "INFO"
        } else {
            Write-Log "Could not enable Continuous Innovation opt-in ($($ciRes.ErrorMessage)); continuing with Update Orchestrator scan." "WARNING"
        }

        $servicingPendingNow = $false
        try { $servicingPendingNow = [bool](Test-IsServicingRebootPending).Pending } catch {}

        if ($wuaRebootRequired -or $servicingPendingNow) {
            Write-Log "Skipping Update Orchestrator interactive pass because a servicing reboot is already pending." "INFO"
            Write-Host " -> Skipping latest/preview orchestrator pass until after pending reboot." -ForegroundColor Yellow
        } else {
            $usoRes = Invoke-UsoInteractiveUpdatePass
            if (-not $usoRes.Supported) {
                Write-Log "Update Orchestrator pass skipped ($($usoRes.ErrorMessage))." "INFO"
            } elseif (-not [string]::IsNullOrWhiteSpace($usoRes.ErrorMessage)) {
                Write-Log "Update Orchestrator interactive scan failed ($($usoRes.ErrorMessage))." "WARNING"
                Write-Host " -> Warning: Update Orchestrator scan failed ($($usoRes.ErrorMessage))." -ForegroundColor Yellow
                $Global:CurrentTaskStatus = "Warning"
            } else {
                foreach ($uTitle in @($usoRes.InstalledTitles)) {
                    if ($uTitle -match 'KB2267602') {
                        $Global:DefenderUpdatedByWu = $true
                    }
                }
                if ($usoRes.RebootRequired -and ($Global:RebootReasons -notcontains "Windows Update requires a reboot")) {
                    $Global:RebootReasons += "Windows Update requires a reboot"
                    Write-Log "Windows Update Orchestrator indicated a reboot is required." "WARNING"
                }

                $usoInst = @($usoRes.InstalledTitles).Count
                $usoFail = @($usoRes.FailedTitles).Count
                $usoInstalledCount = $usoInst

                if ($usoRes.TimedOut) {
                    $tMsg = "Update Orchestrator pass timed out while updates were still in progress ($usoInst installed, $usoFail failed so far). Check Settings > Windows Update."
                    Write-Log $tMsg "WARNING"
                    Write-Host " -> Warning: $tMsg" -ForegroundColor Yellow
                    $Global:CurrentTaskStatus = "Warning"
                } elseif ($usoFail -gt 0) {
                    $fMsg = "Update Orchestrator finished with errors ($usoInst installed, $usoFail failed)."
                    Write-Log $fMsg "WARNING"
                    Write-Host " -> Warning: $fMsg" -ForegroundColor Yellow
                    $Global:CurrentTaskStatus = "Warning"
                } elseif ($usoInst -gt 0) {
                    $sMsg = "Successfully installed $usoInst latest/preview update(s) via Update Orchestrator."
                    Write-Log $sMsg "SUCCESS"
                    Write-Host " -> $sMsg" -ForegroundColor Green
                } elseif ($usoRes.FoundNotAutoStarted) {
                    $nMsg = "Update Orchestrator detected $($usoRes.FoundCount) optional update(s) that did not auto-download (may require manual approval in Settings > Windows Update)."
                    Write-Log $nMsg "INFO"
                    Write-Host " -> Note: $nMsg" -ForegroundColor Yellow
                } else {
                    Write-Log "No additional latest/preview updates found via Update Orchestrator." "INFO"
                    if ($wuaInstalledCount -eq 0 -and $wuaFailedCount -eq 0) {
                        Write-Host " -> System is up to date." -ForegroundColor Green
                    }
                }
            }
        }
    }

    $postUso = Resolve-WindowsUpdatePostUsoOutcome `
        -WuaHardFailError $wuaHardFailError `
        -WuaInstalledCount $wuaInstalledCount `
        -WuaFailedCount $wuaFailedCount `
        -UsoInstalledCount $usoInstalledCount
    if ($postUso.Action -eq "DowngradeToWarning") {
        Write-Log $postUso.Message "WARNING"
        Write-Host " -> Warning: $($postUso.Message)" -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Warning"
    } elseif ($postUso.Action -eq "ThrowFailed") {
        throw $postUso.Message
    }
}
}

# TASK 1B: MICROSOFT DEFENDER DEFINITIONS
if ($Plan.DefenderUpdates) {
Invoke-MaintenanceTask -TaskName "Microsoft Defender Definitions" -EstTime "5-20 Seconds" -Action {
    $defState = Get-DefenderStatusSafe
    if (-not $defState.ServiceRunning) {
        Write-Log "Microsoft Defender Antivirus service (WinDefend) is disabled or not running. Skipping." "INFO"
        Write-Host " -> Skipped: Microsoft Defender Antivirus is not active (3rd-party AV or disabled)." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Skipped"
        return
    }

    $mpStatus = $defState.Status
    if (-not $mpStatus) {
        Write-Log "Could not query Microsoft Defender status ($($defState.ErrorMessage)). Skipping." "WARNING"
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
    $afterState = Get-DefenderStatusSafe
    $afterStatus = $afterState.Status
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
        $mdmMsg = $_.Exception.Message
        $mdmHr  = if ($_.Exception -and $null -ne $_.Exception.HResult) { "0x$(([int]$_.Exception.HResult).ToString('X8'))" } else { "" }
        $isMissingProvider = ($mdmHr -in @("0x8004100E", "0x80041010")) -or ($mdmMsg -match '(?i)Invalid namespace|Invalid class|not found|not supported')
        if ($isMissingProvider) {
            Write-Log "Microsoft Store MDM CIM provider ($Namespace`:$ClassName) is unavailable ($mdmHr $mdmMsg). Skipping Store background scan." "WARNING"
            Write-Host " -> Skipped: Microsoft Store MDM scan API is unavailable on this Windows edition/policy. Open Microsoft Store -> Downloads to update manually." -ForegroundColor Yellow
            $Global:CurrentTaskStatus = "Skipped"
            return
        }
        Write-Log "Could not trigger Microsoft Store background scan via MDM CIM ($mdmHr $mdmMsg)." "WARNING"
        Write-Host " -> Warning: Could not trigger Microsoft Store background scan ($mdmMsg). Open Microsoft Store -> Downloads to check manually." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Warning"
        return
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

    # Diff installed AppX versions before vs. after to log updated Store apps (only when both snapshots succeeded)
    $AfterAppx = & $GetAppxSnapshot
    $UpdatedApps = @()
    if ($BeforeAppx.Count -gt 0 -and $AfterAppx.Count -gt 0) {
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
    } elseif ($BeforeAppx.Count -eq 0 -or $AfterAppx.Count -eq 0) {
        Write-Log "Skipped AppX before/after version diff because one of the package snapshots was unavailable (Before=$($BeforeAppx.Count), After=$($AfterAppx.Count))." "WARNING"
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
    $wslUpdSw = [System.Diagnostics.Stopwatch]::StartNew()
    $wslUpdTimeoutSec = 600
    $nextBeatSec = 15
    $wslTimedOut = $false
    $stdout = ""
    $stderr = ""
    $exitCode = -1

    try {
        while (-not $proc.WaitForExit(1000)) {
            if ($wslUpdSw.Elapsed.TotalSeconds -ge $wslUpdTimeoutSec) {
                $wslTimedOut = $true
                try { $proc.Kill() } catch {}
                break
            }
            if ($wslUpdSw.Elapsed.TotalSeconds -ge $nextBeatSec) {
                Write-Host (" -> Still updating WSL platform ({0:mm\:ss} elapsed)..." -f $wslUpdSw.Elapsed) -ForegroundColor Gray
                $nextBeatSec += 15
            }
        }
        if (-not $wslTimedOut) {
            $stdout = if ($stdoutTask.Wait(5000)) { ($stdoutTask.GetAwaiter().GetResult() -replace "`0", "").Trim() } else { "" }
            $stderr = if ($stderrTask.Wait(5000)) { ($stderrTask.GetAwaiter().GetResult() -replace "`0", "").Trim() } else { "" }
            $exitCode = [int]$proc.ExitCode
        }
    } finally {
        $wslUpdSw.Stop()
        try { if (-not $proc.HasExited) { $proc.Kill() } } catch {}
        $proc.Dispose()
    }

    if ($wslTimedOut) {
        Write-Log "wsl.exe --update timed out after 10 minutes and was terminated." "WARNING"
        Write-Host " -> Warning: wsl.exe --update timed out after 10 minutes." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Warning"
        return
    }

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

# TASK 4D: WSL DISTRO PACKAGE UPGRADES (ADVANCED GROUP - INSIDE-DISTRO NON-INTERACTIVE UPGRADES)
if ($Plan.WslDistroPackages) {
Invoke-MaintenanceTask -TaskName "WSL Distro Package Upgrades" -EstTime "30 Seconds - 5 Minutes" -Action {
    $wslState = Get-WslVersionState
    if (-not $wslState.Installed) {
        Write-Log "WSL is not installed or enabled on this PC. Skipping WSL Distro Package Upgrades." "INFO"
        Write-Host " -> Skipped: WSL is not installed on this PC." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Skipped"
        return
    }

    $myDistros = @(Get-RegisteredWslDistros -CurrentUserOnly)
    if ($myDistros.Count -eq 0) {
        $currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
        $desktopUser = Get-InteractiveDesktopUser
        $allDistros  = @(Get-RegisteredWslDistros)
        if ($desktopUser -and ($desktopUser -ine $currentUser) -and ($allDistros.Count -gt 0)) {
            $otsMsg = "Over-the-Shoulder UAC detected: elevated account ($currentUser) has no WSL distributions, while signed-in desktop user '$desktopUser' owns $($allDistros.Count) distribution(s). Run WSL package upgrades directly as '$desktopUser'."
            Write-Log $otsMsg "WARNING"
            Write-Host " -> Warning: $otsMsg" -ForegroundColor Yellow
            $Global:CurrentTaskStatus = "Warning"
            return
        }

        Write-Log "No WSL distributions are registered for user '$currentUser'. Skipping." "INFO"
        Write-Host " -> Skipped: No WSL distributions registered." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Skipped"
        return
    }

    $applianceDistros = @($myDistros | Where-Object { $_.IsAppliance })
    foreach ($app in $applianceDistros) {
        Write-Log "  Skipping container-engine appliance distro '$($app.Name)' during package upgrade." "INFO"
    }

    $userDistros = @($myDistros | Where-Object { -not $_.IsAppliance })
    if ($userDistros.Count -eq 0) {
        Write-Log "Only container-appliance WSL distros found ($($applianceDistros.Name -join ', ')); no user Linux distros to upgrade." "INFO"
        Write-Host " -> Skipped: Only container-appliance distros ($($applianceDistros.Name -join ', ')) are present." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Skipped"
        return
    }

    $posixUpgradeCmd = 'set -e; if command -v apt-get >/dev/null 2>&1; then export DEBIAN_FRONTEND=noninteractive; apt-get update -q; apt-get dist-upgrade -y -q -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold; apt-get autoremove -y -q; apt-get clean; elif command -v dnf >/dev/null 2>&1; then dnf upgrade -y; dnf clean all; elif command -v apk >/dev/null 2>&1; then apk update; apk upgrade; elif command -v pacman >/dev/null 2>&1; then pacman -Syu --noconfirm; pacman -Sc --noconfirm; elif command -v zypper >/dev/null 2>&1; then zypper --non-interactive refresh; zypper --non-interactive update; zypper clean --all; else echo WINDETOX_NO_PKG_MGR; exit 42; fi; if command -v fstrim >/dev/null 2>&1; then fstrim -av 2>/dev/null || true; fi'

    $distroTimeoutSec = 600
    $upgradedCount = 0
    $warnCount     = 0

    Write-Host "Upgrading packages non-interactively across $($userDistros.Count) WSL distribution(s): $($userDistros.Name -join ', ')..." -ForegroundColor Cyan

    foreach ($distro in $userDistros) {
        Write-Log "  Starting inside-distro package upgrade for '$($distro.Name)'..." "INFO"
        Write-Host "  - Upgrading '$($distro.Name)'..." -ForegroundColor Cyan

        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $wslState.WslPath
        $psi.Arguments = Format-WslExecArguments -DistroGuid $distro.Guid -DistroName $distro.Name -PosixCommand $posixUpgradeCmd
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

        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $nextBeatSec = 15
        $timedOut = $false

        try {
            while (-not $proc.WaitForExit(1000)) {
                if ($sw.Elapsed.TotalSeconds -ge $distroTimeoutSec) {
                    $timedOut = $true
                    try { $proc.Kill() } catch {}
                    break
                }
                if ($sw.Elapsed.TotalSeconds -ge $nextBeatSec) {
                    Write-Host ("    Still upgrading packages in '{0}' ({1:mm\:ss} elapsed)..." -f $distro.Name, $sw.Elapsed) -ForegroundColor Gray
                    $nextBeatSec += 15
                }
            }

            if ($timedOut) {
                $warnCount++
                try { Invoke-BoundedWslCommand -WslPath $wslState.WslPath -Arguments (Format-WslTerminateArguments -DistroName $distro.Name) -TimeoutSeconds 15 | Out-Null } catch {}
                Write-Log "  WSL package upgrade in '$($distro.Name)' timed out after 10 minutes and was terminated." "WARNING"
                Write-Host "    Warning: '$($distro.Name)' timed out after 10 minutes (terminated)." -ForegroundColor Yellow
                continue
            }

            $stdout = ($outTask.GetAwaiter().GetResult() -replace "`0", "").Trim()
            $stderr = ($errTask.GetAwaiter().GetResult() -replace "`0", "").Trim()
            $code   = [int]$proc.ExitCode
        } finally {
            $sw.Stop()
            $proc.Dispose()
        }

        if ($code -eq 42 -or $stdout -match 'WINDETOX_NO_PKG_MGR') {
            Write-Log "  Skipped '$($distro.Name)': no supported package manager (apt-get/dnf/apk/pacman/zypper) found." "INFO"
            Write-Host "    Skipped '$($distro.Name)' (no supported package manager found)." -ForegroundColor Yellow
            continue
        }

        if ($code -ne 0) {
            $warnCount++
            $errTail = if ($stderr) { $stderr } elseif ($stdout) { (($stdout -split "\r?\n") | Select-Object -Last 3) -join " | " } else { "no output" }
            Write-Log "  Package upgrade in '$($distro.Name)' exited with code $code ($errTail)." "WARNING"
            Write-Host "    Warning: '$($distro.Name)' exited with code $code." -ForegroundColor Yellow
            continue
        }

        $upgradedCount++
        Write-Log "  Package upgrade + cache clean completed in '$($distro.Name)'." "SUCCESS"
        Write-Host "    '$($distro.Name)' packages upgraded and package cache cleaned." -ForegroundColor Green
    }

    if ($warnCount -gt 0) {
        $Global:CurrentTaskStatus = "Warning"
        Write-Host " -> Completed WSL package upgrades ($upgradedCount succeeded, $warnCount warning(s))." -ForegroundColor Yellow
    } elseif ($upgradedCount -eq 0) {
        $Global:CurrentTaskStatus = "Skipped"
        Write-Host " -> No supported package managers were upgraded across WSL distros." -ForegroundColor Yellow
    } else {
        Write-Host " -> Upgraded packages in $upgradedCount WSL distribution(s)." -ForegroundColor Green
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

    $cleanProc = Start-Process -FilePath "dism.exe" -ArgumentList "/Online /Cleanup-Image /StartComponentCleanup /English" -PassThru -NoNewWindow
    $dismCleanSw = [System.Diagnostics.Stopwatch]::StartNew()
    $dismCleanTimedOut = $false
    $cleanExit = -1
    try {
        while (-not $cleanProc.WaitForExit(1000)) {
            if ($dismCleanSw.Elapsed.TotalMinutes -ge 45) {
                $dismCleanTimedOut = $true
                try { $cleanProc.Kill() } catch {}
                break
            }
        }
        if (-not $dismCleanTimedOut) {
            $cleanExit = [int]$cleanProc.ExitCode
        }
    } finally {
        $dismCleanSw.Stop()
        try { if (-not $cleanProc.HasExited) { $cleanProc.Kill() } } catch {}
        try { $cleanProc.Dispose() } catch {}
    }
    if ($dismCleanTimedOut) {
        Write-Log "DISM /StartComponentCleanup timed out after 45 minutes and was terminated." "WARNING"
        Write-Host " -> Warning: DISM /StartComponentCleanup timed out after 45 minutes." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Warning"
        return
    }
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
    Write-Host " -> Tip: During Disk Cleanup, for some odd reason just clicking or hovering the mouse over the small Disk Cleanup window makes it progress faster." -ForegroundColor Gray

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
        try { if ($cleanProc -and (-not $cleanProc.HasExited)) { $cleanProc.Kill() } } catch {}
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

# TASK 5C: NATIVE TEMP, WINGET CACHE, & DELIVERY OPTIMIZATION SWEEP (ALL LOCAL USER PROFILES)
if ($Plan.TempCacheSweep) {
Invoke-MaintenanceTask -TaskName "Temp, WinGet & Cache Cleanup" -EstTime "10-30 Seconds" -Action {
    $freeBefore   = Get-SystemDriveFreeBytes
    $cutoff24h    = (Get-Date).AddHours(-24)
    $userProfiles = @(Get-LocalUserProfileRoots)
    $targets      = @(Build-MultiProfileTempSweepTargets -Profiles $userProfiles -Cutoff24h $cutoff24h)

    $totalFilesDeleted   = 0
    $totalBytesDeleted   = [int64]0
    $totalLockedSkipped  = 0
    $totalReparseSkipped = 0

    $profNames = if ($userProfiles.Count -gt 0) { ($userProfiles | ForEach-Object { $_.ProfileName }) -join ", " } else { "current profile" }
    Write-Log ("Multi-profile Temp/WER/WinGet sweep across {0} local user profile(s): {1}" -f $userProfiles.Count, $profNames) "INFO"
    Write-Host ("Sweeping abandoned temp files (>24h), CrashDumps, WER, WinGet caches ({0} profile(s): {1}), WU cache, and DO cache..." -f [Math]::Max(1, $userProfiles.Count), $profNames) -ForegroundColor Cyan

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

# TASK 5D: STALE PRINT SPOOLER & ABANDONED BITS QUEUE CLEANUP (>24H STUCK JOBS)
if ($Plan.SpoolerBitsCleanup) {
Invoke-MaintenanceTask -TaskName "Print Spooler & BITS Cleanup" -EstTime "1-5 Seconds" -Action {
    Write-Host "Checking Print Spooler folder and BITS background transfer queue for abandoned (>24h) jobs..." -ForegroundColor Cyan
    $cutoff24h = (Get-Date).AddHours(-24)

    $spoolRes = Invoke-StalePrintSpoolerCleanup -OlderThan $cutoff24h
    $spoolSizeStr = Format-ByteSize -Bytes $spoolRes.DeletedBytes
    if ($spoolRes.DeletedFiles -gt 0) {
        $cycleNote = if ($spoolRes.SpoolerCycled) { " (Spooler service cleanly cycled)" } elseif ($spoolRes.ActiveRecentFiles -gt 0) { " (kept Spooler running for $($spoolRes.ActiveRecentFiles) recent job file(s))" } else { "" }
        Write-Log "  Print Spooler: removed $($spoolRes.DeletedFiles) stale file(s) ($spoolSizeStr)$cycleNote." "SUCCESS"
        Write-Host "  - Print Spooler: removed $($spoolRes.DeletedFiles) stale print file(s) ($spoolSizeStr)$cycleNote." -ForegroundColor Green
    } else {
        Write-Log "  Print Spooler: clean (0 stale >24h print files; recent files=$($spoolRes.ActiveRecentFiles))." "INFO"
        Write-Host "  - Print Spooler: clean (0 stale >24h print files)." -ForegroundColor Gray
    }

    if ($spoolRes.RestartWarning) {
        Write-Log "  Print Spooler service did not report Running state within 15s after cleanup." "WARNING"
        Write-Host "  - Warning: Print Spooler service did not restart cleanly within 15s." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Warning"
    }

    $bitsRes = Invoke-AbandonedBitsCleanup
    if ($bitsRes.Skipped) {
        Write-Log "  BITS Queue: skipped ($($bitsRes.Reason))." "INFO"
        Write-Host "  - BITS Queue: skipped ($($bitsRes.Reason))." -ForegroundColor Gray
    } elseif ($bitsRes.RemovedJobs -gt 0) {
        Write-Log ("  BITS Queue: removed {0} abandoned job(s) out of {1} inspected ({2})." -f $bitsRes.RemovedJobs, $bitsRes.InspectedJobs, ($bitsRes.RemovedNames -join "; ")) "SUCCESS"
        Write-Host ("  - BITS Queue: removed {0} abandoned transfer job(s)." -f $bitsRes.RemovedJobs) -ForegroundColor Green
    } else {
        Write-Log ("  BITS Queue: clean (0 abandoned jobs out of {0} inspected)." -f $bitsRes.InspectedJobs) "INFO"
        Write-Host ("  - BITS Queue: clean ({0} active/recent job(s) untouched)." -f $bitsRes.InspectedJobs) -ForegroundColor Gray
    }

    if ($bitsRes.FailedJobs -gt 0) {
        Write-Log "  BITS Queue: $($bitsRes.FailedJobs) abandoned job(s) could not be removed." "WARNING"
        Write-Host "  - Warning: $($bitsRes.FailedJobs) abandoned BITS job(s) could not be removed." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Warning"
    }

    if ($Global:CurrentTaskStatus -eq "Success") {
        Write-Host (" -> Print Spooler & BITS cleanup finished ({0} spool file(s), {1} BITS job(s) removed)." -f $spoolRes.DeletedFiles, $bitsRes.RemovedJobs) -ForegroundColor Green
    }
}
}

# TASK 5E: WSL2 VIRTUAL DISK COMPACTION (ADVANCED GROUP - RUNS RIGHT BEFORE SSD RE-TRIM)
if ($Plan.WslVhdxCompact) {
Invoke-MaintenanceTask -TaskName "WSL2 Virtual Disk Compaction" -EstTime "15 Seconds - 3 Minutes" -Action {
    $wslState = Get-WslVersionState
    if (-not $wslState.Installed) {
        Write-Log "WSL is not installed or enabled on this PC. Skipping WSL2 Virtual Disk Compaction." "INFO"
        Write-Host " -> Skipped: WSL is not installed on this PC." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Skipped"
        return
    }

    $wsl2Distros = @(Get-RegisteredWslDistros | Where-Object {
        $_.IsWsl2 -and (-not [string]::IsNullOrWhiteSpace($_.VhdxPath)) -and (Test-Path -LiteralPath $_.VhdxPath -PathType Leaf)
    })

    if ($wsl2Distros.Count -eq 0) {
        Write-Log "No WSL2 virtual disk (.vhdx) files found across local user profiles. Skipping." "INFO"
        Write-Host " -> Skipped: No WSL2 virtual disk (.vhdx) files found." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Skipped"
        return
    }

    $minVhdxBytes = 64MB
    $candidates = @()
    foreach ($d in $wsl2Distros) {
        try {
            $fi = Get-Item -LiteralPath $d.VhdxPath -Force -ErrorAction Stop
            if ($fi.Length -ge $minVhdxBytes) {
                $candidates += [PSCustomObject]@{
                    Distro = $d
                    Size   = [int64]$fi.Length
                }
            } else {
                Write-Log ("  Skipping '{0}' ({1} < 64 MB; too small to benefit from compaction)." -f $d.Name, (Format-ByteSize -Bytes $fi.Length)) "INFO"
            }
        } catch {}
    }

    if ($candidates.Count -eq 0) {
        Write-Log "All discovered WSL2 virtual disks are under 64 MB; no compaction needed." "INFO"
        Write-Host " -> All WSL2 virtual disks are under 64 MB (no compaction needed)." -ForegroundColor Green
        return
    }

    $dockerProcs = @(Get-Process -Name "Docker Desktop", "com.docker.backend" -ErrorAction SilentlyContinue)
    $isDockerRunning = ($dockerProcs.Count -gt 0)

    if ($isDockerRunning) {
        Write-Log "Docker Desktop is currently running; skipping 'wsl --shutdown' to avoid interrupting active containers." "INFO"
        Write-Host " -> Notice: Docker Desktop is running; skipping global 'wsl --shutdown' to protect running containers." -ForegroundColor Yellow
    } else {
        Write-Log "Shutting down WSL2 lightweight VM (wsl.exe --shutdown) so virtual disks can be compacted cleanly..." "INFO"
        Write-Host "Shutting down WSL2 utility VM (wsl --shutdown) before compacting $($candidates.Count) virtual disk(s)..." -ForegroundColor Cyan
        $shutRes = Invoke-BoundedWslCommand -WslPath $wslState.WslPath -Arguments "--shutdown" -TimeoutSeconds 30
        if ($shutRes.TimedOut) {
            Write-Log "wsl.exe --shutdown timed out after 30s; proceeding with per-file lock checks." "WARNING"
        }
        Start-Sleep -Seconds 1
    }

    $diskpartExe = Join-Path -Path $env:SystemRoot -ChildPath "System32\diskpart.exe"
    if (-not (Test-Path -LiteralPath $diskpartExe)) { $diskpartExe = "diskpart.exe" }

    $totalReclaimed = [int64]0
    $compactedCount = 0
    $warnCount      = 0
    $dpTimeoutSec   = 600

    foreach ($entry in $candidates) {
        $d        = $entry.Distro
        $vhdxPath = $d.VhdxPath

        if ($isDockerRunning -and $d.IsAppliance) {
            $warnCount++
            Write-Log "  Skipped '$($d.Name)' ($vhdxPath): Docker Desktop is running. Quit Docker Desktop before compacting Docker's WSL2 disk." "WARNING"
            Write-Host "  - Skipped '$($d.Name)': Docker Desktop is currently running." -ForegroundColor Yellow
            continue
        }

        if ($isDockerRunning) {
            Invoke-BoundedWslCommand -WslPath $wslState.WslPath -Arguments (Format-WslTerminateArguments -DistroName $d.Name) -TimeoutSeconds 20 | Out-Null
            Start-Sleep -Milliseconds 500
        }

        # Verify exclusive VHDX file handle (vmwp.exe holds locks while any WSL2 VM session keeps the disk mounted)
        $isLocked = $false
        try {
            $probeStream = [System.IO.File]::Open($vhdxPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            $probeStream.Dispose()
        } catch {
            $isLocked = $true
        }

        if ($isLocked) {
            $warnCount++
            $lockHint = if ($isDockerRunning) { "Docker Desktop is keeping the WSL2 VM active; quit Docker Desktop and re-run to compact." } else { "VHDX is still locked by another process/VM worker." }
            Write-Log "  Could not compact '$($d.Name)' ($vhdxPath): file is currently locked. $lockHint" "WARNING"
            Write-Host "  - Warning: '$($d.Name)' VHDX is still in use ($lockHint)" -ForegroundColor Yellow
            continue
        }

        $beforeBytes = [int64]0
        try { $beforeBytes = [int64](Get-Item -LiteralPath $vhdxPath -Force -ErrorAction Stop).Length } catch { $beforeBytes = $entry.Size }

        $tempDpScript = Join-Path -Path $env:TEMP -ChildPath ("windetox_diskpart_" + [guid]::NewGuid().ToString("N") + ".txt")
        $detachScript = $null
        $dpStarted = $false
        $dpCleanComplete = $false

        Write-Log ("  Compacting '{0}' ({1}, current size: {2}) via diskpart..." -f $d.Name, $vhdxPath, (Format-ByteSize -Bytes $beforeBytes)) "INFO"
        Write-Host ("  - Compacting '{0}' ({1})..." -f $d.Name, (Format-ByteSize -Bytes $beforeBytes)) -ForegroundColor Cyan

        try {
            $dpBody = Build-DiskpartCompactScript -VhdxPath $vhdxPath
            [System.IO.File]::WriteAllText($tempDpScript, $dpBody, [System.Text.Encoding]::ASCII)

            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $diskpartExe
            $psi.Arguments = "/s `"$tempDpScript`""
            $psi.UseShellExecute = $false
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.CreateNoWindow = $true

            $proc = New-Object System.Diagnostics.Process
            $proc.StartInfo = $psi
            $proc.Start() | Out-Null
            $dpStarted = $true

            $outTask = $proc.StandardOutput.ReadToEndAsync()
            $errTask = $proc.StandardError.ReadToEndAsync()
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $nextBeat = 15
            $timedOut = $false

            try {
                while (-not $proc.WaitForExit(1000)) {
                    if ($sw.Elapsed.TotalSeconds -ge $dpTimeoutSec) {
                        $timedOut = $true
                        try { $proc.Kill() } catch {}
                        break
                    }
                    if ($sw.Elapsed.TotalSeconds -ge $nextBeat) {
                        Write-Host ("    Still compacting '{0}' ({1:mm\:ss} elapsed)..." -f $d.Name, $sw.Elapsed) -ForegroundColor Gray
                        $nextBeat += 15
                    }
                }

                if ($timedOut) {
                    $warnCount++
                    Write-Log "  diskpart compaction timed out after 10 minutes on '$($d.Name)' ($vhdxPath)." "WARNING"
                    Write-Host "    Warning: diskpart timed out after 10 minutes on '$($d.Name)'." -ForegroundColor Yellow
                    continue
                }

                $dpOut  = if ($outTask.Wait(5000)) { $outTask.GetAwaiter().GetResult() } else { "" }
                $dpErr  = if ($errTask.Wait(5000)) { $errTask.GetAwaiter().GetResult() } else { "" }
                $dpCode = [int]$proc.ExitCode
                if ($dpCode -eq 0) { $dpCleanComplete = $true }
            } finally {
                $sw.Stop()
                try { if (-not $proc.HasExited) { $proc.Kill() } } catch {}
                $proc.Dispose()
            }

            if ($dpCode -ne 0) {
                $warnCount++
                $dpTail = ((($dpOut + "`n" + $dpErr) -split "\r?\n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) | Select-Object -Last 3) -join " | "
                Write-Log "  diskpart exited with code $dpCode on '$($d.Name)' ($dpTail)." "WARNING"
                Write-Host "    Warning: diskpart exited with code $dpCode on '$($d.Name)'." -ForegroundColor Yellow
                continue
            }

            $afterBytes = $beforeBytes
            try { $afterBytes = [int64](Get-Item -LiteralPath $vhdxPath -Force -ErrorAction Stop).Length } catch {}
            $savedBytes = [Math]::Max([int64]0, ($beforeBytes - $afterBytes))
            $totalReclaimed += $savedBytes
            $compactedCount++

            $beforeStr = Format-ByteSize -Bytes $beforeBytes
            $afterStr  = Format-ByteSize -Bytes $afterBytes
            $savedStr  = Format-ByteSize -Bytes $savedBytes
            Write-Log "  Compacted '$($d.Name)': $beforeStr -> $afterStr (reclaimed $savedStr)." "SUCCESS"
            Write-Host "    '$($d.Name)': $beforeStr -> $afterStr (reclaimed $savedStr)." -ForegroundColor Green
        } finally {
            # Always attempt readonly VHDX detach if diskpart was interrupted (Ctrl+C, timeout, or non-zero exit)
            if ($dpStarted -and (-not $dpCleanComplete)) {
                try {
                    $detachScript = Join-Path -Path $env:TEMP -ChildPath ("windetox_diskpart_detach_" + [guid]::NewGuid().ToString("N") + ".txt")
                    [System.IO.File]::WriteAllText($detachScript, (Build-DiskpartCompactScript -VhdxPath $vhdxPath -DetachOnly), [System.Text.Encoding]::ASCII)
                    $detProc = Start-Process -FilePath $diskpartExe -ArgumentList "/s `"$detachScript`"" -PassThru -NoNewWindow
                    if (-not $detProc.WaitForExit(20000)) { try { $detProc.Kill() } catch {} }
                    try { $detProc.Dispose() } catch {}
                } catch {}
            }
            if ($tempDpScript -and (Test-Path -LiteralPath $tempDpScript)) {
                Remove-Item -LiteralPath $tempDpScript -Force -ErrorAction SilentlyContinue
            }
            if ($detachScript -and (Test-Path -LiteralPath $detachScript)) {
                Remove-Item -LiteralPath $detachScript -Force -ErrorAction SilentlyContinue
            }
        }
    }

    $totStr = Format-ByteSize -Bytes $totalReclaimed
    if ($warnCount -gt 0) {
        $Global:CurrentTaskStatus = "Warning"
        Write-Host " -> Compacted $compactedCount WSL2 disk(s) (reclaimed $totStr) with $warnCount warning(s)." -ForegroundColor Yellow
    } else {
        Write-Host " -> Compacted $compactedCount WSL2 virtual disk(s). Total host space reclaimed: $totStr" -ForegroundColor Green
    }
}
}

# TASK 5F: SSD RE-TRIM OPTIMIZATION (INTERNAL SSDS & THIN VHDXS; SKIPS USB & HDDS)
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
# GROUP 3: SYSTEM HEALTH (WMI/SERVICES, SMART, DEVICE MANAGER, DEFENDER, NTFS, DISM, SFC)
# ===========================================================================

# TASK 6A: WMI REPOSITORY & CORE SERVICES CHECK (+ DEFERRED PHASE 4 SALVAGE; RUNS FIRST TO DIAGNOSE WMI BEFORE CIM CHECKS)
if ($Plan.WmiServicesCheck) {
Invoke-MaintenanceTask -TaskName "WMI & Core Services Check" -EstTime "1-5 Seconds" -Action {
    Write-Host "Verifying WMI repository consistency and mandatory Windows core services..." -ForegroundColor Cyan

    $check = Test-WmiRepositoryAndCoreServices

    if (-not $check.WmiConsistent -and $check.WmiNeedsSalvage) {
        $Global:WmiRepoInconsistent = $true
        $Global:CurrentTaskStatus = "Warning"
        Write-Log "  WMI Repository INCONSISTENT: $($check.WmiReason). Non-destructive salvage queued for Phase 4 post-run menu." "WARNING"
        Write-Host "  - Warning: $($check.WmiReason). WMI salvage will be offered after the summary report." -ForegroundColor Yellow
    } elseif ($check.WmiHasWarning) {
        $Global:CurrentTaskStatus = "Warning"
        Write-Log "  WMI check warning: $($check.WmiReason)" "WARNING"
        Write-Host "  - Warning: $($check.WmiReason)" -ForegroundColor Yellow
    } else {
        Write-Log "  WMI Repository verified consistent ($($check.WmiReason))." "SUCCESS"
        Write-Host "  - WMI Repository: Consistent." -ForegroundColor Green
    }

    foreach ($note in $check.ServiceNotes) {
        Write-Log "  Service note: $note" "INFO"
        Write-Host "  - Info: $note." -ForegroundColor Gray
    }

    if ($check.HealedServices.Count -gt 0) {
        Write-Log "  Self-healed stopped core service(s): $($check.HealedServices -join ', ')." "SUCCESS"
        Write-Host "  - Started stopped core service(s): $($check.HealedServices -join ', ')." -ForegroundColor Green
    }

    if ($check.ServiceIssues.Count -gt 0) {
        $Global:CurrentTaskStatus = "Warning"
        foreach ($iss in $check.ServiceIssues) {
            Write-Log "  Core service issue: $iss" "WARNING"
            Write-Host "  - Warning: $iss" -ForegroundColor Yellow
        }
    } else {
        Write-Log "  Core Windows services healthy ($($check.HealthyServices)/$($check.TotalServices) verified)." "SUCCESS"
        Write-Host "  - Core Services: $($check.HealthyServices)/$($check.TotalServices) mandatory services running." -ForegroundColor Green
    }
}
}

# TASK 6B: PHYSICAL DRIVE SMART, SSD WEAR & TEMPERATURE CHECK
if ($Plan.DriveSmartCheck) {
Invoke-MaintenanceTask -TaskName "Physical Drive SMART Check" -EstTime "1-3 Seconds" -Action {
    Write-Host "Inspecting internal drive SMART health, SSD wear endurance, temperature, and media error counters..." -ForegroundColor Cyan
    $report = Get-PhysicalDriveSmartReport

    foreach ($ext in $report.SkippedExternal) {
        Write-Log "  Skipped external removable drive: $ext" "INFO"
    }

    foreach ($vd in $report.VirtualDrives) {
        if ($vd.IsWarning) {
            Write-Log "  Virtual drive warning: $($vd.Summary) -> $($vd.Issues -join ', ')" "WARNING"
            Write-Host "  - Warning: $($vd.Summary) ($($vd.Issues -join ', '))" -ForegroundColor Yellow
            $Global:CurrentTaskStatus = "Warning"
        } else {
            Write-Log "  $($vd.Summary) (virtual disk; physical SMART counters omitted)" "INFO"
            Write-Host "  - $($vd.Summary)" -ForegroundColor Gray
        }
    }

    if ($report.PhysicalDrives.Count -eq 0 -and $report.VirtualDrives.Count -eq 0) {
        Write-Log "No internal physical or virtual drives returned by Windows Storage API." "WARNING"
        Write-Host " -> Skipped: No internal physical drives detected." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Skipped"
        return
    }

    $warnDrives = 0
    foreach ($pd in $report.PhysicalDrives) {
        if ($pd.IsWarning) {
            $warnDrives++
            Write-Log "  DRIVE WARNING: $($pd.Summary) -> $($pd.Issues -join '; ')" "WARNING"
            Write-Host "  - WARNING: $($pd.Summary) -> $($pd.Issues -join '; ')" -ForegroundColor Yellow
            $Global:CurrentTaskStatus = "Warning"
        } else {
            Write-Log "  $($pd.Summary)" "SUCCESS"
            Write-Host "  - $($pd.Summary)" -ForegroundColor Green
        }
    }

    if ($report.UnmappedPredictFailure) {
        $warnDrives++
        Write-Log "  WMI MSStorageDriver_FailurePredictStatus reported PredictFailure=True on an internal storage controller!" "WARNING"
        Write-Host "  - WARNING: Storage controller reported SMART PredictFailure=True! Back up important data immediately." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Warning"
    }

    if ($Global:CurrentTaskStatus -eq "Warning") {
        Write-Host " -> Drive health warning(s) detected! Verify backups for flagged drive(s)." -ForegroundColor Yellow
    } elseif ($report.PhysicalDrives.Count -eq 0) {
        Write-Log "Running exclusively on virtual disk storage ($($report.VirtualDrives.Count) virtual disk(s) healthy)." "INFO"
        Write-Host " -> Virtual disk storage verified healthy ($($report.VirtualDrives.Count) virtual disk(s); no physical SMART sensors on VM/VHDX)." -ForegroundColor Green
    } else {
        Write-Host " -> All $($report.PhysicalDrives.Count) internal physical drive(s) verified healthy." -ForegroundColor Green
    }
}
}

# TASK 6C: DEVICE MANAGER HARDWARE & DRIVER ERROR CHECK
if ($Plan.DeviceManagerCheck) {
Invoke-MaintenanceTask -TaskName "Device Manager Error Check" -EstTime "1-3 Seconds" -Action {
    Write-Host "Auditing Plug and Play (PnP) hardware devices for broken or missing drivers..." -ForegroundColor Cyan

    $nonZeroDevices = @()
    try {
        $nonZeroDevices = @(Get-CimInstance -ClassName Win32_PnpEntity -Filter "ConfigManagerErrorCode <> 0" -ErrorAction Stop)
    } catch {
        $cimErr = $_.Exception.Message
        $Global:WmiRepoInconsistent = $true
        $Global:CurrentTaskStatus = "Warning"
        Write-Log "Device Manager CIM query (Win32_PnpEntity) failed ($cimErr). Queuing WMI Repository Salvage for Phase 4." "WARNING"
        Write-Host " -> Warning: Could not query Win32_PnpEntity via WMI ($cimErr). WMI salvage will be offered after the summary report." -ForegroundColor Yellow
        return
    }
    $classified = Classify-PnpDeviceErrors -Devices $nonZeroDevices

    if ($classified.IgnoredPhantomCount -gt 0) {
        Write-Log "  Ignored $($classified.IgnoredPhantomCount) disconnected phantom device(s) (Code 45)." "INFO"
    }

    foreach ($dis in $classified.DisabledDevices) {
        Write-Log "  Disabled device (info): $($dis.Summary)" "INFO"
        Write-Host "  - Info (user-disabled): $($dis.Summary)" -ForegroundColor Gray
    }

    foreach ($reb in $classified.RebootDevices) {
        Write-Log "  Device pending restart: $($reb.Summary)" "WARNING"
        Write-Host "  - Pending restart: $($reb.Summary)" -ForegroundColor Yellow
    }
    if ($classified.NeedsReboot) {
        $Global:RebootReasons += "Hardware device(s) in Device Manager require a restart ($($classified.RebootDevices.Count) device(s) with Code 14)"
    }

    foreach ($flt in $classified.FaultDevices) {
        Write-Log "  Device error: $($flt.Summary)" "WARNING"
        Write-Host "  - Warning: $($flt.Summary)" -ForegroundColor Yellow
    }

    if ($classified.HasWarnings) {
        $Global:CurrentTaskStatus = "Warning"
        $totFaults = $classified.FaultDevices.Count + $classified.RebootDevices.Count
        Write-Host " -> Device Manager found $totFaults device(s) needing attention (open devmgmt.msc for details)." -ForegroundColor Yellow
    } else {
        $disNote = if ($classified.DisabledDevices.Count -gt 0) { " ($($classified.DisabledDevices.Count) user-disabled device(s) noted)" } else { "" }
        Write-Log "Device Manager check passed: 0 broken hardware devices$disNote." "SUCCESS"
        Write-Host " -> All active hardware devices and drivers are healthy$disNote." -ForegroundColor Green
    }
}
}

# TASK 6D: MICROSOFT DEFENDER QUICK MALWARE SCAN (ACTIVE MEMORY & STARTUP; [S] SKIP HOTKEY)
if ($Plan.DefenderQuickScan) {
Invoke-MaintenanceTask -TaskName "Defender Quick Malware Scan" -EstTime "1-3 Minutes" -Action {
    Write-Host "Running Microsoft Defender Quick Malware Scan across active memory, startup items, and system folders..." -ForegroundColor Cyan
    $scanRes = Invoke-DefenderQuickScanWithTimeout -TimeoutSeconds 900

    switch ($scanRes.Status) {
        "Success" {
            Write-Log $scanRes.Message "SUCCESS"
            Write-Host " -> $($scanRes.Message)" -ForegroundColor Green
        }
        "Skipped" {
            Write-Log $scanRes.Message "INFO"
            Write-Host " -> Skipped: $($scanRes.Message)" -ForegroundColor Yellow
            $Global:CurrentTaskStatus = "Skipped"
        }
        default {
            Write-Log $scanRes.Message "WARNING"
            Write-Host " -> Warning: $($scanRes.Message)" -ForegroundColor Yellow
            $Global:CurrentTaskStatus = "Warning"
        }
    }
}
}

# TASK 6E: ONLINE NTFS FILESYSTEM SCAN (ZERO-REBOOT; DEFERRED REPAIR IN PHASE 4)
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

    $Scan = Start-Process -FilePath "dism.exe" -ArgumentList "/Online /Cleanup-Image /ScanHealth" -PassThru -NoNewWindow
    $scanSw = [System.Diagnostics.Stopwatch]::StartNew()
    $scanTimedOut = $false
    $ScanExit = -1
    try {
        while (-not $Scan.WaitForExit(1000)) {
            if ($scanSw.Elapsed.TotalMinutes -ge 45) {
                $scanTimedOut = $true
                try { $Scan.Kill() } catch {}
                break
            }
        }
        if (-not $scanTimedOut) {
            $ScanExit = [int]$Scan.ExitCode
        }
    } finally {
        $scanSw.Stop()
        try { if (-not $Scan.HasExited) { $Scan.Kill() } } catch {}
        try { $Scan.Dispose() } catch {}
    }
    if ($scanTimedOut) {
        $Global:DismHealthState = "Unknown"
        Write-Log "DISM ScanHealth timed out after 45 minutes and was terminated." "WARNING"
        Write-Host " -> Warning: DISM ScanHealth timed out after 45 minutes." -ForegroundColor Yellow
        $Global:CurrentTaskStatus = "Warning"
        return
    }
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
                    $yesChars = New-Object System.Collections.Generic.List[string]
                    $locYes = Get-LocalizedYesChar
                    $yesChars.Add($locYes) | Out-Null
                    if ($locYes -ine "Y") { $yesChars.Add("Y") | Out-Null }

                    $scheduledOk = $false
                    $lastExit = -1
                    foreach ($yc in $yesChars) {
                        $chkProc = Start-Process -FilePath "cmd.exe" -ArgumentList "/c `"echo $yc|chkdsk.exe ${dl}: /spotfix`"" -NoNewWindow -Wait -PassThru
                        $lastExit = [int]$chkProc.ExitCode
                        Write-Log "chkdsk ${dl}: /spotfix (confirm='$yc') exited with code $lastExit." "INFO"

                        # Verify whether Windows actually registered boot-time autochk or marked the volume dirty
                        $bootExec = @()
                        try {
                            $bootExec = @((Get-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager" -Name "BootExecute" -ErrorAction Stop).BootExecute)
                        } catch {}
                        $hasBootEntry = (@($bootExec | Where-Object { $_ -match "(?i)autochk.*($dl`:|/spotfix)" }).Count -gt 0)
                        if ($hasBootEntry) {
                            $scheduledOk = $true
                            break
                        }
                    }

                    if ($scheduledOk) {
                        $Global:RebootReasons += "Scheduled boot-time NTFS SpotFix on ${dl}:"
                        Write-Log "Verified BootExecute contains scheduled boot-time NTFS SpotFix for ${dl}:." "SUCCESS"
                        Write-Host " -> Boot-time NTFS SpotFix scheduled for ${dl}: on next restart." -ForegroundColor Green
                    } else {
                        Write-Log "Could not confirm boot-time NTFS SpotFix scheduling in BootExecute (last exit code: $lastExit)." "WARNING"
                        Write-Host " -> Warning: Could not confirm boot-time SpotFix scheduling (localized prompt or locked state)." -ForegroundColor Yellow
                        Write-Host "    Run 'chkdsk ${dl}: /spotfix' manually in an elevated terminal and confirm at the prompt." -ForegroundColor Yellow
                        $Global:CurrentTaskStatus = "Warning"
                    }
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

# 4B. Interactive WMI Repository Salvage Menu
if ($Global:WmiRepoInconsistent) {
    Write-Host "`n==========================================" -ForegroundColor Yellow
    Write-Host "   ADDITIONAL MAINTENANCE: WMI SALVAGE" -ForegroundColor Yellow
    Write-Host "==========================================" -ForegroundColor Yellow
    Write-Host "WinDetox detected an inconsistent WMI repository during System Health checks." -ForegroundColor Yellow

    $wmiOpts = @(
        [PSCustomObject]@{ Key = "Salvage"; Label = "Run non-destructive WMI Repository Salvage (winmgmt /salvagerepository)"; Description = "Repairs WMI repository index inconsistencies while preserving existing classes and data." }
        [PSCustomObject]@{ Key = "Skip";    Label = "Skip WMI salvage for now";                                                Description = "Leave WMI repository unchanged and continue." }
    )

    $wmiChoice = Show-ChoiceMenu -Title "Repair WMI Repository inconsistency now?" -Subtitle "Note: Destructive /resetrepository is never used." -Options $wmiOpts -InitialIndex 0
    if ($wmiChoice -eq "Salvage") {
        Invoke-MaintenanceTask -TaskName "WMI Repository Salvage" -EstTime "30 Seconds - 3 Minutes" -Action {
            Write-Log "User selected post-run WMI repository salvage (winmgmt.exe /salvagerepository)." "INFO"
            Write-Host "Running winmgmt.exe /salvagerepository..." -ForegroundColor Cyan

            $salvRes = Invoke-WinmgmtCommandWithTimeout -Arguments "/salvagerepository" -TimeoutSeconds 300 -HeartbeatLabel "winmgmt /salvagerepository"
            if ($salvRes.TimedOut) {
                Write-Log "winmgmt.exe /salvagerepository timed out after 5 minutes." "WARNING"
                Write-Host " -> Warning: winmgmt /salvagerepository timed out after 5 minutes." -ForegroundColor Yellow
                $Global:CurrentTaskStatus = "Warning"
                return
            }

            $Global:RebootReasons += "WMI repository salvage was performed"
            Write-Log "winmgmt.exe /salvagerepository exited with code $($salvRes.ExitCode) ($($salvRes.Output))." "INFO"

            $reVerify = Invoke-WinmgmtCommandWithTimeout -Arguments "/verifyrepository" -TimeoutSeconds 30 -HeartbeatLabel "winmgmt /verifyrepository"
            $postVerdict = Evaluate-WinmgmtVerifyResult -TimedOut $reVerify.TimedOut -ExitCode $reVerify.ExitCode -OutputText $reVerify.Output
            if ($postVerdict.IsConsistent -and (-not $postVerdict.HasWarning)) {
                $Global:WmiRepoInconsistent = $false
                Write-Log "Post-salvage WMI verification succeeded: $($postVerdict.Reason)" "SUCCESS"
                Write-Host " -> WMI repository salvage succeeded ($($postVerdict.Reason))." -ForegroundColor Green
            } else {
                Write-Log "Post-salvage WMI check still reported warning: $($postVerdict.Reason)" "WARNING"
                Write-Host " -> Warning: Post-salvage verification reported: $($postVerdict.Reason). Restart Windows and re-check." -ForegroundColor Yellow
                $Global:CurrentTaskStatus = "Warning"
            }
        }
    } else {
        Write-Log "User skipped post-run WMI repository salvage." "INFO"
        Write-Host " -> Skipped WMI repository salvage." -ForegroundColor Yellow
    }
}

# 4C. Interactive DISM Image Repair Menu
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

# 4D. Post-Run Reboot Prompt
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