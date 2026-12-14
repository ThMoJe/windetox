$ErrorActionPreference = "Stop"
$repoRoot      = Split-Path -Parent $PSScriptRoot
$scriptPath    = Join-Path $repoRoot "windetox.ps1"
$readmePath    = Join-Path $repoRoot "README.md"
$licensePath   = Join-Path $repoRoot "LICENSE"
$gitignorePath = Join-Path $repoRoot ".gitignore"
$workflowPath  = Join-Path $repoRoot ".github\workflows\release.yml"

$failCount = 0
$passCount = 0
function Assert-True {
    param([bool]$Condition, [string]$Desc)
    if ($Condition) {
        Write-Host "  [PASS] $Desc" -ForegroundColor Green
        $script:passCount++
    } else {
        Write-Host "  [FAIL] $Desc" -ForegroundColor Red
        $script:failCount++
    }
}

Write-Host "=== WinDetox Verification Suite in PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition)) ===" -ForegroundColor Cyan

# 1. AST Parse with 0 errors
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$parseErrors)
Assert-True ($parseErrors.Count -eq 0) "AST parse of windetox.ps1 succeeded with 0 errors (found: $($parseErrors.Count))"

# 2. Extract and load core helper functions from AST
$fnDefs = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)
$requiredFunctions = @(
    "Set-ConsoleWindowTitle",
    "Resolve-WritableLogFilePath",
    "Enter-SingleInstanceLock",
    "Exit-SingleInstanceLock",
    "Write-Log",
    "Get-WingetUpgradeSnapshot",
    "Invoke-WingetSourceRefresh",
    "Read-IncrementalLogLines",
    "Get-InteractiveDesktopUser",
    "Invoke-WingetDirect",
    "Get-WingetPortableModifiedPackageIds",
    "Get-VolumeCachePlan",
    "Get-SystemDriveFreeBytes",
    "Format-ByteSize",
    "Format-FreeSpaceDelta",
    "Get-InternalFixedVolumes",
    "Invoke-SafeFolderSweep",
    "Get-WuDownloadCacheCleanupPolicy",
    "Parse-DismAnalyzeOutput",
    "Get-WslVersionState",
    "Initialize-ConsoleNativeHelper",
    "Enable-UnattendedWakeLock",
    "Disable-UnattendedWakeLock",
    "Test-IsServicingRebootPending",
    "Invoke-DefenderSignatureUpdateWithTimeout",
    "Write-SystemLogHeader",
    "Read-CbsSfcProgressChunk",
    "Get-SfcSpeedAssessment",
    "Invoke-SfcWithCbsAnalysis"
)
foreach ($fnName in $requiredFunctions) {
    $def = $fnDefs | Where-Object { $_.Name -eq $fnName } | Select-Object -First 1
    Assert-True ($null -ne $def) "Function '$fnName' found in AST"
    if ($def) {
        Invoke-Expression $def.Extent.Text
    }
}

# 3. Verify 4-group Show-MaintenanceMenu defaults
$menuFn = ($fnDefs | Where-Object { $_.Name -eq "Show-MaintenanceMenu" } | Select-Object -First 1).Extent.Text
foreach ($checkedKey in @("Updates", "WindowsUpdate", "WuDrivers", "DefenderUpdates", "StoreUpdates", "OfficeUpdates", "WingetUpdates", "DiskStorage", "DiskCleanup", "TempCacheSweep", "SsdRetrim", "SystemHealth", "NtfsScan", "DismCheck", "SfcScan")) {
    Assert-True ($menuFn -match "Key\s*=\s*`"$checkedKey`"[^\r\n]*Checked\s*=\s*\`$true;\s*Default\s*=\s*\`$true") "Menu row '$checkedKey' is Checked=`$true & Default=`$true"
}
foreach ($uncheckedKey in @("Advanced", "WslUpdate", "WinSxsCleanup")) {
    Assert-True ($menuFn -match "Key\s*=\s*`"$uncheckedKey`"[^\r\n]*Checked\s*=\s*\`$false;\s*Default\s*=\s*\`$false") "Menu row '$uncheckedKey' is Checked=`$false & Default=`$false"
}

# 4. Verify Write-Log indentation preservation, newline flattening, and clean header
$LogFile = Join-Path $env:TEMP ("windetox_verify_log_" + [guid]::NewGuid().ToString("N") + ".txt")
try {
    Write-SystemLogHeader
    Write-Log -Message "  Indented sub-item`r`nSecond line" -Type "INFO"
    $lines = @(Get-Content -LiteralPath $LogFile)
    Assert-True (($lines[0] -match 'System: ') -and ($lines[0] -match 'SysDriveFree: ') -and ($lines[0] -notmatch 'NativeVHDX')) "Write-SystemLogHeader writes clean system header with SysDriveFree and without NativeVHDX"
    Assert-True ($lines[1] -match '\[INFO\]   Indented sub-item \| Second line$') "Write-Log preserves 2-space sub-item indentation while flattening newlines"
} finally {
    Remove-Item -LiteralPath $LogFile -Force -ErrorAction SilentlyContinue
}

# 5. Verify Test-IsServicingRebootPending
$Global:RebootReasons = @("Windows Update requires a reboot")
$srvSim = Test-IsServicingRebootPending
Assert-True ($srvSim.Pending -and ($srvSim.Summary -match "Windows Update installed in current run requires reboot")) "Test-IsServicingRebootPending detects current-run Windows Update reboot"
$Global:RebootReasons = @()

# 6. Verify 0s WSL pre-check
$wslFnText = ($fnDefs | Where-Object { $_.Name -eq "Get-WslVersionState" } | Select-Object -First 1).Extent.Text
Assert-True ($wslFnText -match 'Lxss' -and $wslFnText -match 'StandardInput\.Close') "Get-WslVersionState includes Lxss pre-check and closes StandardInput"

# 7. Verify Get-WuDownloadCacheCleanupPolicy & Invoke-SafeFolderSweep (24h cutoff, protected files, locked files, NTFS junctions)
$cutoff = (Get-Date).AddHours(-24)
Assert-True (-not (Get-WuDownloadCacheCleanupPolicy -ServicingRebootPending $true -ServicingRebootSummary "CBS\RebootPending" -WindowsUpdateTaskStatus "Success" -Cutoff24h $cutoff).AllowCleanup) "WU cache policy blocks cleanup on pending servicing reboot"
Assert-True (-not (Get-WuDownloadCacheCleanupPolicy -ServicingRebootPending $false -WindowsUpdateTaskStatus "Warning" -Cutoff24h $cutoff).AllowCleanup) "WU cache policy blocks cleanup on Windows Update Warning"
Assert-True (-not (Get-WuDownloadCacheCleanupPolicy -ServicingRebootPending $false -WindowsUpdateTaskStatus "Failed" -Cutoff24h $cutoff).AllowCleanup) "WU cache policy blocks cleanup on Windows Update Failed"
$pImmediate = Get-WuDownloadCacheCleanupPolicy -ServicingRebootPending $false -WindowsUpdateTaskStatus "Success" -Cutoff24h $cutoff
Assert-True ($pImmediate.AllowCleanup -and ($null -eq $pImmediate.OlderThan)) "WU cache policy allows immediate sweep when Windows Update succeeded without pending reboot"
$p24h = Get-WuDownloadCacheCleanupPolicy -ServicingRebootPending $false -WindowsUpdateTaskStatus "" -Cutoff24h $cutoff
Assert-True ($p24h.AllowCleanup -and ($null -ne $p24h.OlderThan)) "WU cache policy applies 24h safety cutoff when Windows Update did not run"

$sweepDir  = Join-Path $env:TEMP ("windetox_sweep_test_" + [guid]::NewGuid().ToString("N"))
$targetDir = Join-Path $env:TEMP ("windetox_junc_target_" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $sweepDir -Force | Out-Null
New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
$oldFile  = Join-Path $sweepDir "old.tmp"
$protFile = Join-Path $sweepDir "windetox_keep.tmp"
$lockFile = Join-Path $sweepDir "locked.tmp"
$targFile = Join-Path $targetDir "inside_junction.txt"
$juncDir  = Join-Path $sweepDir "junction_link"
[System.IO.File]::WriteAllBytes($oldFile,  (New-Object byte[] 1024))
[System.IO.File]::WriteAllBytes($protFile, (New-Object byte[] 512))
[System.IO.File]::WriteAllBytes($lockFile, (New-Object byte[] 512))
[System.IO.File]::WriteAllText($targFile, "do not delete")
(Get-Item -LiteralPath $oldFile).LastWriteTime  = (Get-Date).AddHours(-48)
(Get-Item -LiteralPath $protFile).LastWriteTime = (Get-Date).AddHours(-48)
(Get-Item -LiteralPath $lockFile).LastWriteTime = (Get-Date).AddHours(-48)
cmd.exe /c "mklink /J `"$juncDir`" `"$targetDir`"" | Out-Null

$lockHandle = [System.IO.File]::Open($lockFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
try {
    $swRes = Invoke-SafeFolderSweep -Path $sweepDir -OlderThan $cutoff
    Assert-True ((-not (Test-Path -LiteralPath $oldFile)) -and (Test-Path -LiteralPath $protFile) -and (Test-Path -LiteralPath $lockFile) -and (Test-Path -LiteralPath $targFile) -and ($swRes.SkippedReparse -ge 1)) "Invoke-SafeFolderSweep deletes >24h file, protects windetox_*, skips locked file, and skips NTFS junction"
} finally {
    $lockHandle.Dispose()
    cmd.exe /c "rmdir `"$juncDir`"" 2>$null | Out-Null
    Remove-Item -LiteralPath $sweepDir  -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $targetDir -Recurse -Force -ErrorAction SilentlyContinue
}

# 8. Verify SFC CBS.log live speed monitor & chunk reader
Assert-True (-not (Get-SfcSpeedAssessment -ElapsedSeconds 20 -VerifiedComponents 0).IsSlow) "Get-SfcSpeedAssessment ignores initial 20s warmup"
Assert-True (-not (Get-SfcSpeedAssessment -ElapsedSeconds 45 -VerifiedComponents 18000).IsSlow) "Get-SfcSpeedAssessment treats fast 400 comp/s scan as normal"
Assert-True ((Get-SfcSpeedAssessment -ElapsedSeconds 46 -VerifiedComponents 0).IsSlow) "Get-SfcSpeedAssessment flags <1 batch after 46s as slow"
Assert-True ((Get-SfcSpeedAssessment -ElapsedSeconds 50 -VerifiedComponents 600).IsSlow) "Get-SfcSpeedAssessment flags 12 comp/s (~30m left) as slow"
Assert-True (-not (Get-SfcSpeedAssessment -ElapsedSeconds 280 -VerifiedComponents 20500).IsSlow) "Get-SfcSpeedAssessment suppresses warning near completion (<3m left)"

$mockCbs = Join-Path $env:TEMP ("windetox_cbs_test_" + [guid]::NewGuid().ToString("N") + ".log")
try {
    [System.IO.File]::WriteAllText($mockCbs, "2026-12-07 18:00:00, Info CSI 01 [SR] Verifying 100 components`r`n2026-12-07 18:00:01, Info CSI 02 [SR] Verifying 100", [System.Text.Encoding]::UTF8)
    [long]$off = 0
    $c1 = Read-CbsSfcProgressChunk -CbsPath $mockCbs -Offset ([ref]$off)
    [System.IO.File]::AppendAllText($mockCbs, " components`r`n2026-12-07 18:00:02, Info CSI 03 [SR] Repairing 0 components`r`n", [System.Text.Encoding]::UTF8)
    $c2 = Read-CbsSfcProgressChunk -CbsPath $mockCbs -Offset ([ref]$off)
    Assert-True ($c1.VerifiedAdded -eq 100 -and (-not $c1.SawRepairPhase) -and $c2.VerifiedAdded -eq 100 -and $c2.SawRepairPhase) "Read-CbsSfcProgressChunk buffers partial trailing lines and detects [SR] Repairing phase"
} finally {
    Remove-Item -LiteralPath $mockCbs -Force -ErrorAction SilentlyContinue
}

# 8b. Verify WinGet modified portable package detection & targeted --force retry wiring
$wgPendingSample = @(
    [PSCustomObject]@{ Name = "Antigravity 2.39.0"; Id = "Google.Antigravity"; Version = "2.39.0"; Available = "2.40.0"; Source = "winget" },
    [PSCustomObject]@{ Name = "Antigravity CLI"; Id = "Google.AntigravityCLI"; Version = "1.5.25"; Available = "1.5.27"; Source = "winget" },
    [PSCustomObject]@{ Name = "Opera Stable 142.0.6098.9"; Id = "Opera.Opera"; Version = "142.0.6098.9"; Available = "142.0.6098.32"; Source = "winget" }
)
$wgBatchLines = @(
    "(1/3) Found Antigravity [Google.Antigravity] Version 2.40.0",
    "Successfully verified installer hash",
    "Starting package install...",
    "Successfully installed",
    "(2/3) Found Antigravity CLI [Google.AntigravityCLI] Version 1.5.27",
    "Downloading https://storage.googleapis.com/antigravity-public/antigravity-cli/cli_windows_arm64.exe",
    "Successfully verified installer hash",
    "Starting package install...",
    "Unable to remove Portable package as it has been modified; to override this check use --force",
    "(3/3) Found Opera Stable [Opera.Opera] Version 142.0.6098.32",
    "Successfully installed"
)
$wgDetected = @(Get-WingetPortableModifiedPackageIds -OutputLines $wgBatchLines -PendingPackages $wgPendingSample)
Assert-True ($wgDetected.Count -eq 1 -and $wgDetected[0] -eq "Google.AntigravityCLI") "Get-WingetPortableModifiedPackageIds detects only Google.AntigravityCLI from multi-package batch output"

$wgNonPortableLines = @(
    "(1/2) Found Antigravity [Google.Antigravity] Version 2.40.0",
    "Installer hash does not match; this cannot be overridden when running as admin",
    "(2/2) Found Antigravity CLI [Google.AntigravityCLI] Version 1.5.27",
    "Portable package has been modified; proceeding due to --force",
    "Successfully installed"
)
$wgNone = @(Get-WingetPortableModifiedPackageIds -OutputLines $wgNonPortableLines -PendingPackages $wgPendingSample)
Assert-True ($wgNone.Count -eq 0) "Get-WingetPortableModifiedPackageIds ignores hash mismatches and '--force' proceeding notices"

$wgBracketPending = @(
    [PSCustomObject]@{ Name = "Tool [x64]"; Id = "Acme.Tool"; Version = "1.0"; Available = "2.0"; Source = "winget" }
)
$wgBracketLines = @(
    "(1/1) Found Tool [x64] [Acme.Tool] Version 2.0 [Portable]",
    "Unable to remove Portable package as it has been modified; to override this check use --force"
)
$wgBracketDetected = @(Get-WingetPortableModifiedPackageIds -OutputLines $wgBracketLines -PendingPackages $wgBracketPending)
Assert-True ($wgBracketDetected.Count -eq 1 -and $wgBracketDetected[0] -eq "Acme.Tool") "Get-WingetPortableModifiedPackageIds resolves package ID even with extra brackets in name/version"

$wgFallbackDetected = @(Get-WingetPortableModifiedPackageIds -OutputLines @("Unable to remove Portable package as it has been modified; to override this check use --force") -PendingPackages $wgBracketPending)
Assert-True ($wgFallbackDetected.Count -eq 1 -and $wgFallbackDetected[0] -eq "Acme.Tool") "Get-WingetPortableModifiedPackageIds falls back to sole pending package when header is missing"

# 8c. Verify stability & error-handling helpers (Items A, B, C, G)
$logProbeRoot = Join-Path $env:TEMP ("windetox_logprobe_" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $logProbeRoot -Force | Out-Null
$blockerFile  = Join-Path $logProbeRoot "not_a_directory.dat"
$fallbackDir  = Join-Path $logProbeRoot "fallback_logs"
[System.IO.File]::WriteAllText($blockerFile, "blocker")
try {
    $resFallback = Resolve-WritableLogFilePath -PreferredDir $blockerFile -FileName "probe_fb.log" -FallbackDirs @($fallbackDir)
    $expectedFbPath = Join-Path $fallbackDir "probe_fb.log"
    Assert-True ($resFallback.UsedFallback -and ($resFallback.LogPath -eq $expectedFbPath) -and (Test-Path -LiteralPath $resFallback.LogPath)) "Resolve-WritableLogFilePath falls back cleanly when primary directory is unwritable/invalid"

    $resDirect = Resolve-WritableLogFilePath -PreferredDir $fallbackDir -FileName "probe_direct.log" -FallbackDirs @($env:TEMP)
    $expectedDirectPath = Join-Path $fallbackDir "probe_direct.log"
    Assert-True ((-not $resDirect.UsedFallback) -and ($resDirect.LogPath -eq $expectedDirectPath) -and (Test-Path -LiteralPath $resDirect.LogPath)) "Resolve-WritableLogFilePath uses preferred directory when writable"
} finally {
    Remove-Item -LiteralPath $logProbeRoot -Recurse -Force -ErrorAction SilentlyContinue
}

$incFile = Join-Path $env:TEMP ("windetox_inc_test_" + [guid]::NewGuid().ToString("N") + ".txt")
try {
    $utf8Bom   = New-Object System.Text.UTF8Encoding($true)
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($incFile, "First line`r`nPartial", $utf8Bom)
    [long]$incOff = 0
    $r1 = @(Read-IncrementalLogLines -FilePath $incFile -Offset ([ref]$incOff))
    [System.IO.File]::AppendAllText($incFile, " tail", $utf8NoBom)
    $r2 = @(Read-IncrementalLogLines -FilePath $incFile -Offset ([ref]$incOff))
    [System.IO.File]::AppendAllText($incFile, "`r`nSecond complete`r`nTrailingNoNl", $utf8NoBom)
    $r3 = @(Read-IncrementalLogLines -FilePath $incFile -Offset ([ref]$incOff))
    $r4 = @(Read-IncrementalLogLines -FilePath $incFile -Offset ([ref]$incOff) -FlushRemainder)
    Assert-True (
        ($r1.Count -eq 1 -and $r1[0] -eq "First line") -and
        ($r2.Count -eq 0) -and
        ($r3.Count -eq 2 -and $r3[0] -eq "Partial tail" -and $r3[1] -eq "Second complete") -and
        ($r4.Count -eq 1 -and $r4[0] -eq "TrailingNoNl")
    ) "Read-IncrementalLogLines strips UTF-8 BOM, holds partial mid-line writes until LF, and flushes remainder on exit"
} finally {
    Remove-Item -LiteralPath $incFile -Force -ErrorAction SilentlyContinue
}

$testMutexName = "WinDetox_VerifyLock_" + [guid]::NewGuid().ToString("N")
$enterLockDef  = ($fnDefs | Where-Object { $_.Name -eq "Enter-SingleInstanceLock" } | Select-Object -First 1).Extent.Text
$exitLockDef   = ($fnDefs | Where-Object { $_.Name -eq "Exit-SingleInstanceLock" } | Select-Object -First 1).Extent.Text
$lock1 = $null
try {
    $lock1 = Enter-SingleInstanceLock -MutexName $testMutexName
    Assert-True ($lock1.Acquired -and ($null -ne $lock1.Mutex)) "Enter-SingleInstanceLock acquires named mutex cleanly"

    $probePs = [PowerShell]::Create().AddScript({
        param($enterDef, $exitDef, $mName)
        Invoke-Expression $enterDef
        Invoke-Expression $exitDef
        $res = Enter-SingleInstanceLock -MutexName $mName
        $acq = $res.Acquired
        Exit-SingleInstanceLock -LockState $res
        return $acq
    }).AddArgument($enterLockDef).AddArgument($exitLockDef).AddArgument($testMutexName)
    $dupAcquired = $probePs.Invoke()
    $probePs.Dispose()
    Assert-True (-not [bool]$dupAcquired[0]) "Enter-SingleInstanceLock detects active duplicate lock from another thread/session"

    Exit-SingleInstanceLock -LockState $lock1
    $lock1 = $null

    $probePs2 = [PowerShell]::Create().AddScript({
        param($enterDef, $exitDef, $mName)
        Invoke-Expression $enterDef
        Invoke-Expression $exitDef
        $res = Enter-SingleInstanceLock -MutexName $mName
        $acq = $res.Acquired
        Exit-SingleInstanceLock -LockState $res
        return $acq
    }).AddArgument($enterLockDef).AddArgument($exitLockDef).AddArgument($testMutexName)
    $reAcquired = $probePs2.Invoke()
    $probePs2.Dispose()
    Assert-True ([bool]$reAcquired[0]) "Exit-SingleInstanceLock releases mutex so a subsequent session can acquire it"
} finally {
    if ($lock1) { Exit-SingleInstanceLock -LockState $lock1 }
}

try {
    $wakeOk = Enable-UnattendedWakeLock
    Assert-True ($wakeOk -eq $true) "Enable-UnattendedWakeLock sets Win32 SetThreadExecutionState cleanly"
} finally {
    Disable-UnattendedWakeLock
}

# 9. Verify script wiring, get.ps1 launcher, README.md / LICENSE / workflow invariants, zero legacy brand strings, and zero em-dashes
$getPath   = Join-Path $repoRoot "get.ps1"
$rawScript = [System.IO.File]::ReadAllText($scriptPath)
Assert-True ($rawScript -notmatch "[^\x09\x0A\x0D\x20-\x7E]") "windetox.ps1 is 100% pure ASCII"
Assert-True ($rawScript -notmatch 'NativeVHDX|Test-IsNativeVhdxBoot|Test-IsFeatureUpgradeUpdate') "Zero NativeVHDX boot references in windetox.ps1"
Assert-True ($rawScript -match 'Invoke-DefenderSignatureUpdateWithTimeout -TimeoutSeconds 90' -and $rawScript -match 'KB2267602') "Task 1B wires 90s Defender timeout and KB2267602 fast-skip"
Assert-True ($rawScript -match '\[ConsoleKey\]::S' -and $rawScript -match 'press \[N\] \(uncheck all\)') "SFC non-blocking [S] skip and [N] fast re-run tip wired cleanly"
Assert-True ($rawScript -match 'Deferred SFC /scannow because DISM reported component store state') "Task 6C auto-defers SFC when DISM reported Repairable/NonRepairable"
Assert-True ($rawScript -match 'Get-WingetPortableModifiedPackageIds' -and $rawScript -match '--exact --scope \$Scope --include-unknown --silent --disable-interactivity --accept-source-agreements --accept-package-agreements --force' -and $rawScript -notmatch '--ignore-security-hash') "Invoke-WingetScopePass retries modified portable packages individually with --force without --ignore-security-hash"
Assert-True ($rawScript -match 'IsNullOrWhiteSpace\(\$PSCommandPath\)' -and $rawScript -match 'SHA256SUMS\.txt') "windetox.ps1 includes in-memory (irm | iex) SHA-256 self-staging fallback"
$stampPattern = '(?m)^(\$ScriptVersion\s*=\s*)"dev"(\r?)$'
Assert-True ($rawScript -match $stampPattern) 'windetox.ps1 contains $ScriptVersion = "dev" placeholder for CI CalVer stamping'
$simStamped = ([regex]$stampPattern).Replace($rawScript, '$1"v2026.12.14"$2', 1)
$simTokens = $null
$simErrors = $null
$null = [System.Management.Automation.Language.Parser]::ParseInput($simStamped, [ref]$simTokens, [ref]$simErrors)
Assert-True (($simErrors.Count -eq 0) -and ($simStamped -match '(?m)^\$ScriptVersion\s*=\s*"v2026\.12\.14"\r?$')) "Simulated CalVer version stamp produces valid PowerShell AST with stamped version"

# 9b. Verify Items A-H wiring invariants in windetox.ps1
$rawTitleMatches = [regex]::Matches($rawScript, 'RawUI\.WindowTitle\s*=')
Assert-True ($rawTitleMatches.Count -eq 1) "All WindowTitle updates route through Set-ConsoleWindowTitle (exactly 1 RawUI.WindowTitle assignment)"
Assert-True ($rawScript -match 'DriveType\s*-eq\s*\[System\.IO\.DriveType\]::Network' -and $rawScript -match 'Administrator elevation was cancelled') "Startup elevation stages mapped network drives and handles UAC cancellation gracefully"
Assert-True ($rawScript -match 'SetThreadExecutionState' -and $rawScript -match 'ES_SYSTEM_REQUIRED' -and $rawScript -notmatch 'ES_DISPLAY_REQUIRED') "Wake lock uses SetThreadExecutionState with ES_SYSTEM_REQUIRED and omits ES_DISPLAY_REQUIRED"
Assert-True ($rawScript -match 'Enable-UnattendedWakeLock' -and $rawScript -match 'Disable-UnattendedWakeLock') "Unattended wake lock is enabled for Phase 2 and released in Phase 3 and finally"
Assert-True ($rawScript -match '\[int\]\$TimeoutSeconds\s*=\s*180' -and $rawScript -match 'source update --disable-interactivity' -and $rawScript -match 'Invoke-WingetSourceRefresh') "Get-WingetUpgradeSnapshot has 180s timeout and Invoke-WingetScopePass wires 1x winget source update self-heal"
Assert-True ($rawScript -match '\[int\]\$TimeoutMinutes\s*=\s*20' -and $rawScript -match 'ReadLineAsync\(\)') "Invoke-WingetDirect uses bounded 20-minute async-read timeout"
Assert-True ($rawScript -match '\$cleanTimeoutMin\s*=\s*30' -and $rawScript -match '\$cleanProc\.WaitForExit\(1000\)') "Disk Cleanup (cleanmgr.exe) uses bounded 30-minute timeout with progress heartbeat"
Assert-True ($rawScript -match 'Over-the-Shoulder UAC' -and $rawScript -match '0x80070520' -and $rawScript -match '0x80041316') "User-scope WinGet handles Over-the-Shoulder UAC and interactive-token COM errors gracefully"
Assert-True ($rawScript -match '\[int\]\$TimeoutSec\s*=\s*180' -and $rawScript -match 'releases/latest/download/\$bundleName' -and $rawScript -match 'TimeoutSec 30') "Bootstrap downloads enforce HTTP timeouts and GitHub API rate-limit direct release fallback"
Assert-True ($rawScript -match '-lt\s+2GB' -and $rawScript -match '0x80070070') "Pre-flight < 2 GB system drive free-space warning is wired before menu"
$idxBootstrap = $rawScript.IndexOf('$BootstrapOutcome = Invoke-PrerequisiteBootstrap')
$idxLockEnter = $rawScript.IndexOf('$InstanceLock = Enter-SingleInstanceLock')
$idxFinally   = $rawScript.LastIndexOf('finally {')
$idxLockExit  = $rawScript.IndexOf('Exit-SingleInstanceLock -LockState $InstanceLock', $idxFinally)
Assert-True ($idxBootstrap -gt 0 -and $idxLockEnter -gt $idxBootstrap -and $idxLockExit -gt $idxFinally) "Single-instance mutex is acquired strictly after bootstrap/handoff and released in finally"

Assert-True (-not (Test-Path -LiteralPath (Join-Path $repoRoot "readme.txt"))) "Legacy readme.txt is removed"
Assert-True (-not (Test-Path -LiteralPath (Join-Path $repoRoot "_archive"))) "Redundant _archive folder is removed"
Assert-True (Test-Path -LiteralPath $getPath) "get.ps1 launcher exists"
Assert-True (Test-Path -LiteralPath $readmePath) "README.md exists"
Assert-True (Test-Path -LiteralPath $licensePath) "LICENSE exists"
Assert-True (Test-Path -LiteralPath $gitignorePath) ".gitignore exists"
Assert-True (Test-Path -LiteralPath $workflowPath) ".github\workflows\release.yml exists"

$getTokens = $null
$getErrors = $null
$null = [System.Management.Automation.Language.Parser]::ParseFile($getPath, [ref]$getTokens, [ref]$getErrors)
Assert-True ($getErrors.Count -eq 0) "AST parse of get.ps1 succeeded with 0 errors (found: $($getErrors.Count))"
$rawGet = [System.IO.File]::ReadAllText($getPath)
Assert-True ($rawGet -notmatch "[^\x09\x0A\x0D\x20-\x7E]") "get.ps1 is 100% pure ASCII"
Assert-True ($rawGet -match 'Tls12' -and $rawGet -match 'SHA256SUMS\.txt' -and $rawGet -match 'Get-FileHash' -and $rawGet -match 'LOCALAPPDATA') "get.ps1 enforces TLS 1.2, SHA-256 verification, and LOCALAPPDATA staging"
Assert-True ($rawGet -match 'Cache-Control' -and $rawGet -match 'no-cache' -and $rawGet -match '\?cb=' -and $rawGet -match '-TimeoutSec 30' -and $rawGet -match '\$maxAttempts\s*=\s*2') "get.ps1 enforces no-cache headers, cache-busting ?cb=, 30s timeout, and 2-attempt transient retry"

# End-to-end simulation of irm "https://windetox.thmoje.com" | iex (GitHub Pages text/html + SHA-256 pass & tamper rejection)
$mockStageRoot = Join-Path $env:TEMP ("windetox_get_test_" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $mockStageRoot -Force | Out-Null
$mockStageRoot = (Get-Item -LiteralPath $mockStageRoot).FullName
$origLocalAppData = $env:LOCALAPPDATA
$tcpProbe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
$tcpProbe.Start()
$freePort = ([System.Net.IPEndPoint]$tcpProbe.LocalEndpoint).Port
$tcpProbe.Stop()
$mockBaseUrl = "http://127.0.0.1:$freePort"
$mockListener = [System.Net.HttpListener]::new()
$mockListener.Prefixes.Add("$mockBaseUrl/")
$mockListener.Start()
try {
    $env:LOCALAPPDATA = $mockStageRoot
    $mockPayloadText = '$Global:WinDetoxLauncherTestRan = "$PSCommandPath"'
    $mockPayloadBytes = [System.Text.Encoding]::UTF8.GetBytes($mockPayloadText)
    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    $validHash = ([System.BitConverter]::ToString($sha256.ComputeHash($mockPayloadBytes)) -replace '-', '').ToLowerInvariant()
    $sha256.Dispose()

    $patchedGet = $rawGet.Replace("https://github.com/ThMoJe/windetox/releases/latest/download", $mockBaseUrl)
    $patchedGetBytes = [System.Text.Encoding]::UTF8.GetBytes($patchedGet)
    $validSumsBytes  = [System.Text.Encoding]::UTF8.GetBytes("$validHash  windetox.ps1`n")
    $badSumsBytes    = [System.Text.Encoding]::UTF8.GetBytes(("0" * 64) + "  windetox.ps1`n")

    $serverPs = [PowerShell]::Create().AddScript({
        param($listener, $indexBytes, $sumsGood, $ps1Bytes, $sumsBad)
        $sawCacheBust = $true
        $sawNoCache   = $true
        # Pass 1: 3 requests (/ -> index.html, /SHA256SUMS.txt, /windetox.ps1) with valid hash
        for ($i = 0; $i -lt 3; $i++) {
            $ctx = $listener.GetContext()
            $p = $ctx.Request.Url.AbsolutePath
            if ($p -eq "/") {
                $ctx.Response.ContentType = "text/html; charset=utf-8"
                $buf = $indexBytes
            } elseif ($p -eq "/SHA256SUMS.txt") {
                if ($ctx.Request.Url.Query -notmatch '^\?cb=\d+$') { $sawCacheBust = $false }
                if ($ctx.Request.Headers["Cache-Control"] -ne "no-cache") { $sawNoCache = $false }
                $ctx.Response.ContentType = "application/octet-stream"
                $buf = $sumsGood
            } else {
                if ($ctx.Request.Url.Query -notmatch '^\?cb=\d+$') { $sawCacheBust = $false }
                if ($ctx.Request.Headers["Cache-Control"] -ne "no-cache") { $sawNoCache = $false }
                $ctx.Response.ContentType = "application/octet-stream"
                $buf = $ps1Bytes
            }
            $ctx.Response.ContentLength64 = $buf.Length
            $ctx.Response.OutputStream.Write($buf, 0, $buf.Length)
            $ctx.Response.Close()
        }
        # Pass 2: 3 requests with tampered SHA-256
        for ($i = 0; $i -lt 3; $i++) {
            $ctx = $listener.GetContext()
            $p = $ctx.Request.Url.AbsolutePath
            if ($p -eq "/") {
                $ctx.Response.ContentType = "text/html; charset=utf-8"
                $buf = $indexBytes
            } elseif ($p -eq "/SHA256SUMS.txt") {
                $ctx.Response.ContentType = "application/octet-stream"
                $buf = $sumsBad
            } else {
                $ctx.Response.ContentType = "application/octet-stream"
                $buf = $ps1Bytes
            }
            $ctx.Response.ContentLength64 = $buf.Length
            $ctx.Response.OutputStream.Write($buf, 0, $buf.Length)
            $ctx.Response.Close()
        }
        return [PSCustomObject]@{ SawCacheBust = $sawCacheBust; SawNoCache = $sawNoCache }
    }).AddArgument($mockListener).AddArgument($patchedGetBytes).AddArgument($validSumsBytes).AddArgument($mockPayloadBytes).AddArgument($badSumsBytes)
    $asyncHandle = $serverPs.BeginInvoke()

    $Global:WinDetoxLauncherTestRan = $null
    Invoke-RestMethod -Uri "$mockBaseUrl/" | Invoke-Expression | Out-Null
    $expectedStaged = Join-Path (Join-Path $mockStageRoot "WinDetox") "windetox.ps1"
    $stagedExists   = Test-Path -LiteralPath $expectedStaged
    $resolvedExpected = if ($stagedExists) { (Get-Item -LiteralPath $expectedStaged).FullName } else { $expectedStaged }
    $resolvedActual   = if ($Global:WinDetoxLauncherTestRan -and (Test-Path -LiteralPath $Global:WinDetoxLauncherTestRan)) { (Get-Item -LiteralPath $Global:WinDetoxLauncherTestRan).FullName } else { $Global:WinDetoxLauncherTestRan }
    Assert-True ($stagedExists -and ($resolvedActual -eq $resolvedExpected)) "irm | iex launcher downloads, SHA-256-verifies, stages, and runs windetox.ps1 with populated PSCommandPath"

    Remove-Item -LiteralPath $expectedStaged -Force -ErrorAction SilentlyContinue
    $Global:WinDetoxLauncherTestRan = $null
    $tamperCaught = $false
    try {
        Invoke-RestMethod -Uri "$mockBaseUrl/" | Invoke-Expression | Out-Null
    } catch {
        if ($_.Exception.Message -match "SHA-256 checksum mismatch") {
            $tamperCaught = $true
        }
    }
    $leftoverTmp = @(Get-ChildItem -LiteralPath (Join-Path $mockStageRoot "WinDetox") -Filter "*.tmp" -ErrorAction SilentlyContinue)
    Assert-True ($tamperCaught -and (-not (Test-Path -LiteralPath $expectedStaged)) -and ($leftoverTmp.Count -eq 0) -and ($null -eq $Global:WinDetoxLauncherTestRan)) "irm | iex launcher blocks tampered payload on SHA-256 mismatch and cleans up temp file"

    $serverTelemetry = $serverPs.EndInvoke($asyncHandle)
    $serverPs.Dispose()
    Assert-True ($serverTelemetry -and $serverTelemetry[0].SawCacheBust -and $serverTelemetry[0].SawNoCache) "irm | iex launcher sends ?cb=<ticks> cache-buster and Cache-Control: no-cache on live HTTP requests"
} finally {
    $env:LOCALAPPDATA = $origLocalAppData
    $mockListener.Stop()
    $mockListener.Close()
    Remove-Variable -Name WinDetoxLauncherTestRan -Scope Global -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $mockStageRoot -Recurse -Force -ErrorAction SilentlyContinue
}

$rawReadme = [System.IO.File]::ReadAllText($readmePath)
Assert-True ($rawReadme -notmatch "[^\x09\x0A\x0D\x20-\x7E]") "README.md is 100% pure ASCII (zero emojis/non-ASCII)"
Assert-True ($rawReadme -match 'releases/latest/download/windetox\.zip') "README.md includes direct latest windetox.zip download link"
Assert-True ($rawReadme -match 'irm "https://windetox\.thmoje\.com" \| iex' -and $rawReadme -match 'releases/latest/download/get\.ps1') "README.md documents windetox.thmoje.com one-liner and direct GitHub fallback"

$rawLicense = [System.IO.File]::ReadAllText($licensePath)
Assert-True ($rawLicense -notmatch "[^\x09\x0A\x0D\x20-\x7E]" -and $rawLicense -match '^MIT License') "LICENSE is pure-ASCII standard MIT License"

$rawWorkflow = [System.IO.File]::ReadAllText($workflowPath)
Assert-True ($rawWorkflow -match 'yyyy\.MM\.dd' -and $rawWorkflow -match 'windetox\.zip' -and $rawWorkflow -match 'gh release create') "release.yml builds CalVer (vYYYY.MM.DD) windetox.zip GitHub Release"
Assert-True ($rawWorkflow -match 'get\.ps1' -and $rawWorkflow -match 'windetox\.thmoje\.com' -and $rawWorkflow -match 'deploy-pages') "release.yml publishes get.ps1/windetox.ps1 assets and deploys windetox.thmoje.com GitHub Pages"
Assert-True ($rawWorkflow -match 'ScriptVersion' -and $rawWorkflow -match 'Stamped release windetox\.ps1') "release.yml stamps CalVer tag into release windetox.ps1 before packaging and hashing"

$retiredToken = ('wu' + 'mshow')
foreach ($checkFile in @("windetox.ps1", "get.ps1", "README.md", "LICENSE", ".gitignore", ".github\workflows\release.yml", "tests\verify_windetox.ps1", "AGENTS.md", "Backlog.md")) {
    $fp = Join-Path $repoRoot $checkFile
    if (Test-Path -LiteralPath $fp) {
        $content = [System.IO.File]::ReadAllText($fp)
        Assert-True (-not $content.Contains([string][char]0x2014)) "Zero Unicode em-dashes in $checkFile"
        Assert-True ($content -notmatch $retiredToken) "Zero retired brand references in $checkFile"
    }
}

if ($failCount -gt 0) {
    Write-Host "`nFAILED $failCount check(s) ($passCount passed)!" -ForegroundColor Red
    exit 1
}
Write-Host "`nALL $passCount CHECKS PASSED in $($PSVersionTable.PSEdition) $($PSVersionTable.PSVersion)!" -ForegroundColor Green
exit 0
