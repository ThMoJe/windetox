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
    "Close-ManagedProcess",
    "Invoke-BoundedProcess",
    "Get-WingetUpgradeSnapshot",
    "Invoke-WingetSourceRefresh",
    "New-WingetUserRunnerScript",
    "Read-IncrementalLogLines",
    "Get-InteractiveDesktopUser",
    "Invoke-WingetDirect",
    "Get-WingetPortableModifiedPackageIds",
    "New-MaintenanceMenuRows",
    "Get-VisibleMaintenanceMenuRows",
    "Get-MaintenanceRowCollapsedSuffix",
    "Get-MaintenanceMenuViewport",
    "Get-VolumeCachePlan",
    "Get-SystemDriveFreeBytes",
    "Format-ByteSize",
    "Format-FreeSpaceDelta",
    "Get-InternalFixedVolumes",
    "Invoke-SafeFolderSweep",
    "Get-WuDownloadCacheCleanupPolicy",
    "Parse-DismAnalyzeOutput",
    "Parse-WinSxsCbsCleanupLines",
    "Get-WinSxsCbsCleanupOutcome",
    "Format-WinSxsCleanupSummary",
    "Get-WslVersionState",
    "Initialize-ConsoleNativeHelper",
    "Enable-UnattendedWakeLock",
    "Disable-UnattendedWakeLock",
    "Test-IsServicingRebootPending",
    "Resolve-DefenderMpCmdRunPath",
    "Get-DefenderStatusSafe",
    "Invoke-DefenderSignatureUpdateWithTimeout",
    "Invoke-DefenderQuickScanWithTimeout",
    "Get-LocalizedYesChar",
    "Write-SystemLogHeader",
    "Read-CbsSfcProgressChunk",
    "Get-SfcSpeedAssessment",
    "Invoke-SfcWithCbsAnalysis",
    "ConvertTo-WslDistroRecord",
    "Format-WslExecArguments",
    "Format-WslTerminateArguments",
    "Get-RegisteredWslDistros",
    "ConvertFrom-SystemRestoreCreationTime",
    "Classify-SystemRestoreCreateOutcome",
    "Initialize-SystemRestoreNativeHelper",
    "Get-RecentSystemRestorePoint",
    "Invoke-PreRunSystemRestorePoint",
    "Get-KernelUptimeAssessment",
    "Invoke-WindowsTimeSync",
    "Test-IsEligibleUserProfileEntry",
    "Get-LocalUserProfileRoots",
    "Build-MultiProfileTempSweepTargets",
    "Test-IsAbandonedBitsJob",
    "Invoke-StalePrintSpoolerCleanup",
    "Invoke-AbandonedBitsCleanup",
    "Build-DiskpartCompactScript",
    "Invoke-BoundedWslCommand",
    "Evaluate-PhysicalDriveHealth",
    "Get-PhysicalDriveSmartReport",
    "Get-PnpErrorCodeDescription",
    "Classify-PnpDeviceErrors",
    "Evaluate-WinmgmtVerifyResult",
    "Invoke-WinmgmtCommandWithTimeout",
    "Test-WmiRepositoryAndCoreServices",
    "Enable-WindowsContinuousInnovation",
    "Resume-WindowsUpdatesIfPaused",
    "Get-UsoInteractiveUpdateEvents",
    "Invoke-UsoInteractiveUpdatePass",
    "Test-IsWinSxsComponentError",
    "Resolve-WindowsUpdatePostUsoOutcome"
)
foreach ($fnName in $requiredFunctions) {
    $def = $fnDefs | Where-Object { $_.Name -eq $fnName } | Select-Object -First 1
    Assert-True ($null -ne $def) "Function '$fnName' found in AST"
    if ($def) {
        Invoke-Expression $def.Extent.Text
    }
}

# 3. Verify 4-group collapsible Show-MaintenanceMenu defaults (22 visible rows at startup, 32 total), viewport cursor-anchoring, and Summary TaskName lengths
$menuFn     = ($fnDefs | Where-Object { $_.Name -eq "Show-MaintenanceMenu" } | Select-Object -First 1).Extent.Text
$menuRowsFn = ($fnDefs | Where-Object { $_.Name -eq "New-MaintenanceMenuRows" } | Select-Object -First 1).Extent.Text
$expectedCheckedKeys = @(
    "Updates", "SystemRestorePoint", "TimeSyncUptime", "WindowsUpdate", "WuDrivers", "WuLatestPreview",
    "DefenderUpdates", "StoreUpdates", "OfficeUpdates", "WingetUpdates", "WingetMachine", "WingetUser",
    "DiskStorage", "DiskCleanup", "CleanRecycleBin", "CleanPreviousWindows",
    "TempCacheSweep", "SpoolerBitsCleanup", "SsdRetrim",
    "SystemHealth", "DriveSmartCheck", "DeviceManagerCheck", "WmiServicesCheck",
    "DefenderQuickScan", "NtfsScan", "DismCheck", "SfcScan"
)
foreach ($checkedKey in $expectedCheckedKeys) {
    Assert-True ($menuRowsFn -match "Key\s*=\s*`"$checkedKey`"[^\r\n]*Checked\s*=\s*\`$true;\s*Default\s*=\s*\`$true") "Menu row '$checkedKey' is Checked=`$true & Default=`$true"
}
foreach ($uncheckedKey in @("Advanced", "WslUpdate", "WslDistroPackages", "WslVhdxCompact", "WinSxsCleanup")) {
    Assert-True ($menuRowsFn -match "Key\s*=\s*`"$uncheckedKey`"[^\r\n]*Checked\s*=\s*\`$false;\s*Default\s*=\s*\`$false") "Menu row '$uncheckedKey' is Checked=`$false & Default=`$false"
}

$liveRows = @(New-MaintenanceMenuRows)
$liveByKey = @{}
foreach ($lr in $liveRows) { $liveByKey[$lr.Key] = $lr }
$initVisible = @(Get-VisibleMaintenanceMenuRows -Rows $liveRows)
Assert-True ($liveRows.Count -eq 32 -and $initVisible.Count -eq 22) "Collapsible menu hides 6 sub-toggles and 4 Advanced tasks by default (22 visible rows out of 32)"
Assert-True ($liveByKey["Updates"].Expanded -and $liveByKey["DiskStorage"].Expanded -and $liveByKey["SystemHealth"].Expanded -and (-not $liveByKey["Advanced"].Expanded) -and (-not $liveByKey["WindowsUpdate"].Expanded) -and (-not $liveByKey["WingetUpdates"].Expanded) -and (-not $liveByKey["DiskCleanup"].Expanded)) "Default expanded state: 3 active groups expanded; sub-option tasks and GROUP: Advanced collapsed"
Assert-True (
    ((Get-MaintenanceRowCollapsedSuffix -Row $liveByKey["WindowsUpdate"] -AllRows $liveRows -ByKey $liveByKey) -eq " [+Drivers, +Latest]") -and
    ((Get-MaintenanceRowCollapsedSuffix -Row $liveByKey["WingetUpdates"] -AllRows $liveRows -ByKey $liveByKey) -eq " [Machine, User]") -and
    ((Get-MaintenanceRowCollapsedSuffix -Row $liveByKey["DiskCleanup"]   -AllRows $liveRows -ByKey $liveByKey) -eq " [+Recycle Bin, +Windows.old]") -and
    ((Get-MaintenanceRowCollapsedSuffix -Row $liveByKey["Advanced"]      -AllRows $liveRows -ByKey $liveByKey) -eq " (0/4 selected)")
) "Get-MaintenanceRowCollapsedSuffix renders inline active sub-option summaries when collapsed"
$liveByKey["Advanced"].Expanded = $true
$liveByKey["WindowsUpdate"].Expanded = $true
$liveByKey["WingetUpdates"].Expanded = $true
$liveByKey["DiskCleanup"].Expanded = $true
$allExpandedVisible = @(Get-VisibleMaintenanceMenuRows -Rows $liveRows)
Assert-True ($allExpandedVisible.Count -eq 32) "Expanding all collapsible groups and parent tasks reveals all 32 rows"

# 3b. Verify Enable-WindowsContinuousInnovation against isolated HKCU test keys (normal enable + idempotent + GP block)
$ciTestRoot = "HKCU:\Software\WinDetox_VerifyCI_$([Guid]::NewGuid().ToString('N').Substring(0,8))"
$ciSettingsPath = Join-Path $ciTestRoot "UXSettings"
$ciPolicyPath   = Join-Path $ciTestRoot "Policy"
try {
    $ciFirst = Enable-WindowsContinuousInnovation -RegistryPath $ciSettingsPath -PolicyPath $ciPolicyPath -SkipUsoRefresh
    Assert-True ($ciFirst.Enabled -and $ciFirst.Changed -and (-not $ciFirst.PolicyBlocked)) "Enable-WindowsContinuousInnovation enables IsContinuousInnovationOptedIn=1 when unset"
    $ciSecond = Enable-WindowsContinuousInnovation -RegistryPath $ciSettingsPath -PolicyPath $ciPolicyPath -SkipUsoRefresh
    Assert-True ($ciSecond.Enabled -and (-not $ciSecond.Changed) -and (-not $ciSecond.PolicyBlocked)) "Enable-WindowsContinuousInnovation is idempotent when already enabled"
    New-Item -Path $ciPolicyPath -Force | Out-Null
    Set-ItemProperty -Path $ciPolicyPath -Name "AllowTemporaryEnterpriseFeatureControl" -Value 0 -Type DWord
    $ciBlocked = Enable-WindowsContinuousInnovation -RegistryPath $ciSettingsPath -PolicyPath $ciPolicyPath -SkipUsoRefresh
    Assert-True ((-not $ciBlocked.Enabled) -and $ciBlocked.PolicyBlocked) "Enable-WindowsContinuousInnovation respects AllowTemporaryEnterpriseFeatureControl=0 Group Policy"

    # 3b2. Verify Get-UsoInteractiveUpdateEvents runs cleanly in both PS 5.1 and PS 7 (no Generic.List @() binder crash)
    $usoEvTest = @(Get-UsoInteractiveUpdateEvents -Since (Get-Date).AddMinutes(-15))
    Assert-True ($null -ne $usoEvTest) "Get-UsoInteractiveUpdateEvents returns cleanly without ArgumentException in $($PSVersionTable.PSEdition) $($PSVersionTable.PSVersion)"

    # 3b3. Verify Test-IsWinSxsComponentError and Resolve-WindowsUpdatePostUsoOutcome (WUA ResultCode 4 -> USO recovery + cache guard)
    Assert-True (
        (Test-IsWinSxsComponentError -HResultHex "0x800736B3") -and
        (Test-IsWinSxsComponentError -HResultHex "0x800f081f") -and
        (-not (Test-IsWinSxsComponentError -HResultHex "0x80240016")) -and
        (-not (Test-IsWinSxsComponentError -HResultHex ""))
    ) "Test-IsWinSxsComponentError identifies WinSxS/CBS HResults (0x800736B3, 0x800F081F) accurately"
    $outClean   = Resolve-WindowsUpdatePostUsoOutcome -WuaHardFailError "" -WuaInstalledCount 1 -WuaFailedCount 0 -UsoInstalledCount 0
    $outPartial = Resolve-WindowsUpdatePostUsoOutcome -WuaHardFailError "Windows Update failed with Result Code 4 (0 succeeded, 1 failed)." -WuaInstalledCount 0 -WuaFailedCount 1 -UsoInstalledCount 1
    $outFailed  = Resolve-WindowsUpdatePostUsoOutcome -WuaHardFailError "Windows Update failed with Result Code 4 (0 succeeded, 1 failed)." -WuaInstalledCount 0 -WuaFailedCount 1 -UsoInstalledCount 0
    Assert-True (
        ($outClean.Action   -eq "None") -and
        ($outPartial.Action -eq "DowngradeToWarning") -and
        ($outFailed.Action  -eq "ThrowFailed")
    ) "Resolve-WindowsUpdatePostUsoOutcome downgrades to Warning when USO/WUA installed >= 1 update and throws Failed when 0 installed"

    # 3c. Verify Resume-WindowsUpdatesIfPaused clears UX pause timestamps and UpdatePolicy pause flags
    $wuUxPath  = Join-Path $ciTestRoot "PauseUX"
    $wuPolPath = Join-Path $ciTestRoot "PauseUpdatePolicy"
    New-Item -Path $wuUxPath -Force | Out-Null
    New-Item -Path $wuPolPath -Force | Out-Null
    $unpausedRes = Resume-WindowsUpdatesIfPaused -UxSettingsPath $wuUxPath -UpdatePolicyPath $wuPolPath -SkipUsoRefresh
    Assert-True ((-not $unpausedRes.WasPaused) -and (-not $unpausedRes.Resumed)) "Resume-WindowsUpdatesIfPaused is a no-op when updates are not paused"
    $futureIso = (Get-Date).ToUniversalTime().AddDays(3).ToString("yyyy-MM-ddTHH:mm:ssZ")
    Set-ItemProperty -Path $wuUxPath -Name "PauseUpdatesExpiryTime" -Value $futureIso -Type String
    Set-ItemProperty -Path $wuUxPath -Name "PauseUpdatesStartTime" -Value $futureIso -Type String
    Set-ItemProperty -Path $wuUxPath -Name "PauseQualityUpdatesEndTime" -Value $futureIso -Type String
    Set-ItemProperty -Path $wuPolPath -Name "PausedFeatureStatus" -Value 1 -Type DWord
    Set-ItemProperty -Path $wuPolPath -Name "PausedQualityStatus" -Value 1 -Type DWord
    $resumedRes = Resume-WindowsUpdatesIfPaused -UxSettingsPath $wuUxPath -UpdatePolicyPath $wuPolPath -SkipUsoRefresh
    $uxAfter = Get-ItemProperty -Path $wuUxPath -ErrorAction SilentlyContinue
    $polAfter = Get-ItemProperty -Path $wuPolPath -ErrorAction SilentlyContinue
    Assert-True (
        $resumedRes.WasPaused -and $resumedRes.Resumed -and
        ($null -eq $uxAfter.PSObject.Properties["PauseUpdatesExpiryTime"]) -and
        ($null -eq $uxAfter.PSObject.Properties["PauseUpdatesStartTime"]) -and
        ($null -eq $uxAfter.PSObject.Properties["PauseQualityUpdatesEndTime"]) -and
        ([int]$polAfter.PausedFeatureStatus -eq 0) -and
        ([int]$polAfter.PausedQualityStatus -eq 0)
    ) "Resume-WindowsUpdatesIfPaused clears UX pause keys and resets UpdatePolicy pause flags to 0"
} finally {
    if (Test-Path -LiteralPath $ciTestRoot) {
        Remove-Item -LiteralPath $ciTestRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
Assert-True ($menuFn -match 'LeftArrow' -and $menuFn -match 'RightArrow' -and $menuFn -match 'PageUp' -and $menuFn -match 'PageDown' -and $menuFn -match 'Get-MaintenanceMenuViewport' -and $menuFn -match '\$anchorOffset' -and $menuFn -match 'SetCursorPosition\(0,\s*\$anchorRow\)') "Show-MaintenanceMenu wires Left/Right fold navigation, PageUp/PageDown scrollable viewport, ghost-line clearing, and cursor-anchoring"
Assert-True ($menuFn -match 'BE PATIENT:' -and $menuFn -match 'RUN MULTIPLE TIMES:' -and $menuFn -match '(?:BE PATIENT:|RUN MULTIPLE TIMES:)[\s\S]*Select the updates and maintenance tasks to run now:') "Show-MaintenanceMenu renders BE PATIENT and RUN MULTIPLE TIMES notices directly under title"

# 3d. Verify Get-MaintenanceMenuViewport windowed scrolling math for short, normal, and ultra-tiny terminals
$vpFit = Get-MaintenanceMenuViewport -TotalRows 22 -SelectedIndex 5 -ScrollOffset 0 -MaxBodyLines 25
Assert-True ($vpFit.StartIndex -eq 0 -and $vpFit.VisibleCount -eq 22 -and (-not $vpFit.ShowTopIndicator) -and (-not $vpFit.ShowBottomIndicator) -and $vpFit.RenderedBodyLines -eq 22) "Viewport renders all rows with zero indicators when terminal fits full menu"

$vpTop = Get-MaintenanceMenuViewport -TotalRows 22 -SelectedIndex 0 -ScrollOffset 0 -MaxBodyLines 15
Assert-True ($vpTop.StartIndex -eq 0 -and $vpTop.VisibleCount -eq 14 -and (-not $vpTop.ShowTopIndicator) -and $vpTop.ShowBottomIndicator -and $vpTop.BelowCount -eq 8 -and $vpTop.RenderedBodyLines -eq 15) "Viewport at top of short window reserves 1 bottom indicator line and stays within MaxBodyLines"

$vpMid = Get-MaintenanceMenuViewport -TotalRows 22 -SelectedIndex 14 -ScrollOffset 0 -MaxBodyLines 15
Assert-True ($vpMid.StartIndex -eq 2 -and $vpMid.VisibleCount -eq 13 -and $vpMid.ShowTopIndicator -and $vpMid.ShowBottomIndicator -and $vpMid.AboveCount -eq 2 -and $vpMid.BelowCount -eq 7 -and $vpMid.RenderedBodyLines -eq 15) "Viewport scrolling mid-list shows both top and bottom indicators and keeps SelectedIndex visible"

$vpBot = Get-MaintenanceMenuViewport -TotalRows 22 -SelectedIndex 21 -ScrollOffset 2 -MaxBodyLines 15
Assert-True ($vpBot.StartIndex -eq 8 -and $vpBot.VisibleCount -eq 14 -and $vpBot.ShowTopIndicator -and (-not $vpBot.ShowBottomIndicator) -and $vpBot.AboveCount -eq 8 -and $vpBot.BelowCount -eq 0 -and $vpBot.RenderedBodyLines -eq 15) "Viewport at bottom drops bottom indicator and fills MaxBodyLines"

$vpWrapTop = Get-MaintenanceMenuViewport -TotalRows 22 -SelectedIndex 0 -ScrollOffset 8 -MaxBodyLines 15
Assert-True ($vpWrapTop.StartIndex -eq 0 -and (-not $vpWrapTop.ShowTopIndicator) -and $vpWrapTop.ShowBottomIndicator -and $vpWrapTop.RenderedBodyLines -eq 15) "Viewport wraps cleanly back to top from bottom"

$vpCollapse = Get-MaintenanceMenuViewport -TotalRows 18 -SelectedIndex 17 -ScrollOffset 10 -MaxBodyLines 15
Assert-True ($vpCollapse.StartIndex -eq 4 -and $vpCollapse.VisibleCount -eq 14 -and $vpCollapse.ShowTopIndicator -and (-not $vpCollapse.ShowBottomIndicator) -and $vpCollapse.RenderedBodyLines -eq 15) "Viewport pulls ScrollOffset up to avoid empty gap when collapsing rows near bottom"

$vpTiny3 = Get-MaintenanceMenuViewport -TotalRows 22 -SelectedIndex 5 -ScrollOffset 5 -MaxBodyLines 3
Assert-True ($vpTiny3.StartIndex -eq 5 -and $vpTiny3.VisibleCount -eq 1 -and $vpTiny3.ShowTopIndicator -and $vpTiny3.ShowBottomIndicator -and $vpTiny3.RenderedBodyLines -eq 3) "Viewport handles 3-line body with both indicators and 1 visible row"

$vpTiny2 = Get-MaintenanceMenuViewport -TotalRows 22 -SelectedIndex 10 -ScrollOffset 0 -MaxBodyLines 2
Assert-True ($vpTiny2.StartIndex -eq 9 -and $vpTiny2.VisibleCount -eq 2 -and (-not $vpTiny2.ShowTopIndicator) -and (-not $vpTiny2.ShowBottomIndicator) -and $vpTiny2.RenderedBodyLines -eq 2) "Viewport handles ultra-tiny 2-line body without overflow"

$taskCallAsts = @($ast.FindAll({
    param($n)
    ($n -is [System.Management.Automation.Language.CommandAst]) -and ($n.GetCommandName() -eq "Invoke-MaintenanceTask")
}, $true))
Assert-True ($taskCallAsts.Count -ge 23) "Found all Invoke-MaintenanceTask call sites in AST (count: $($taskCallAsts.Count))"
$overlongTaskNames = @()
foreach ($cmdAst in $taskCallAsts) {
    $elems = $cmdAst.CommandElements
    for ($idx = 0; $idx -lt ($elems.Count - 1); $idx++) {
        if ($elems[$idx].Extent.Text -eq "-TaskName") {
            $valText = $elems[$idx + 1].Extent.Text.Trim('"', "'")
            $simText = ($valText -replace '\$\{?(dl|driveLetter)\}?:', 'C:')
            if ($simText -notmatch '^\$' -and $simText.Length -gt 32) {
                $overlongTaskNames += "$simText ($($simText.Length))"
            }
        }
    }
}
Assert-True ($overlongTaskNames.Count -eq 0) "Every Invoke-MaintenanceTask -TaskName is <= 32 chars for 34-char Summary column alignment"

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
$boundedFnText = ($fnDefs | Where-Object { $_.Name -eq "Invoke-BoundedProcess" } | Select-Object -First 1).Extent.Text
Assert-True ($wslFnText -match 'Lxss' -and $wslFnText -match 'CloseStandardInput\s*=\s*\$true' -and $boundedFnText -match 'StandardInput\.Close') "Get-WslVersionState includes Lxss pre-check and closes StandardInput via Invoke-BoundedProcess"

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
$protPs1  = Join-Path $sweepDir "windetox.ps1"
$protLog  = Join-Path $sweepDir "TESTPC_WinDetox_Log_20261201-1000.txt"
$lockFile = Join-Path $sweepDir "locked.tmp"
$targFile = Join-Path $targetDir "inside_junction.txt"
$juncDir  = Join-Path $sweepDir "junction_link"
[System.IO.File]::WriteAllBytes($oldFile,  (New-Object byte[] 1024))
[System.IO.File]::WriteAllBytes($protFile, (New-Object byte[] 512))
[System.IO.File]::WriteAllBytes($protPs1,  (New-Object byte[] 512))
[System.IO.File]::WriteAllBytes($protLog,  (New-Object byte[] 512))
[System.IO.File]::WriteAllBytes($lockFile, (New-Object byte[] 512))
[System.IO.File]::WriteAllText($targFile, "do not delete")
(Get-Item -LiteralPath $oldFile).LastWriteTime  = (Get-Date).AddHours(-48)
(Get-Item -LiteralPath $protFile).LastWriteTime = (Get-Date).AddHours(-48)
(Get-Item -LiteralPath $protPs1).LastWriteTime  = (Get-Date).AddHours(-48)
(Get-Item -LiteralPath $protLog).LastWriteTime  = (Get-Date).AddHours(-48)
(Get-Item -LiteralPath $lockFile).LastWriteTime = (Get-Date).AddHours(-48)
cmd.exe /c "mklink /J `"$juncDir`" `"$targetDir`"" | Out-Null

$lockHandle = [System.IO.File]::Open($lockFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
try {
    $swRes = Invoke-SafeFolderSweep -Path $sweepDir -OlderThan $cutoff
    Assert-True ((-not (Test-Path -LiteralPath $oldFile)) -and (Test-Path -LiteralPath $protFile) -and (Test-Path -LiteralPath $protPs1) -and (Test-Path -LiteralPath $protLog) -and (Test-Path -LiteralPath $lockFile) -and (Test-Path -LiteralPath $targFile) -and ($swRes.SkippedReparse -ge 1)) "Invoke-SafeFolderSweep deletes >24h file, protects windetox.ps1 / *_WinDetox_Log_* / windetox_*, skips locked file, and skips NTFS junction"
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

# 8a. Verify WinSxS DISM analyze parser, CBS deep-clean/scavenge log parser (including rotation fallback), and completion summary formatter
$dismAnalyzeSample = @"
Deployment Image Servicing and Management tool
Version: 10.0.26100.10068

Windows Explorer Reported Size of Component Store : 6.89 GB
Actual Size of Component Store : 6.83 GB
    Shared with Windows : 4.52 GB
    Backups and Disabled Features : 2.31 GB
    Cache and Temporary Data : 86.10 KB

Date of Last Cleanup : 2026-12-23 18:36:12
Number of Reclaimable Packages : 2
Component Store Cleanup Recommended : Yes
"@
$anParsed = Parse-DismAnalyzeOutput -OutputText $dismAnalyzeSample
Assert-True (
    ($anParsed.ActualSize -eq "6.83 GB") -and
    ($anParsed.BackupsSize -eq "2.31 GB") -and
    ($anParsed.ReclaimablePackages -eq 2) -and
    ($anParsed.CleanupRecommended -eq $true)
) "Parse-DismAnalyzeOutput parses size, backups, reclaimable packages, and cleanup recommendation accurately"

$cbsWinSxsSample = @(
    "2026-12-26 14:58:57, Info                  CBS    Maint: launch type: StartComponentCleanup",
    "2026-12-26 14:59:41, Info                  CBS    Maint: Deepclean: packages pruned: 113",
    "2026-12-26 14:59:41, Info                  CBS    Maint: Deepclean: packages removed: 1",
    "2026-12-26 15:00:03, Info                  CBS    Scavenge: Completed, disposition: 0X1",
    "2026-12-26 15:00:03, Info                  CBS    Maint: completed, interruptions: 0, (this pass: time: 66 seconds, used space change: 156664 KiB, hr: S_OK, source: N/A)"
)
$cbsParsed = Parse-WinSxsCbsCleanupLines -CbsLines $cbsWinSxsSample
Assert-True (
    $cbsParsed.FoundSummary -and
    ($cbsParsed.PackagesPruned -eq 113) -and
    ($cbsParsed.PackagesRemoved -eq 1) -and
    $cbsParsed.ScavengeCompleted -and
    $cbsParsed.MaintCompleted
) "Parse-WinSxsCbsCleanupLines extracts pruned/removed package counts and scavenge completion from CBS lines"

$sumZeroDelta = Format-WinSxsCleanupSummary -ExitCode 0 -ReclaimedText "0.0 MB (within normal background OS activity)" -FreeDeltaBytes 0 -CbsSummary $cbsParsed -SystemDriveLabel "C:"
Assert-True (
    ($sumZeroDelta.ConsoleMessage -match '113 package\(s\) pruned, 1 superseded package\(s\) removed, component store scavenged') -and
    ($sumZeroDelta.ConsoleMessage -match 'CBS stages unlinked files for background/Disk Cleanup removal') -and
    ($sumZeroDelta.LogMessage -match 'ExitCode: 0')
) "Format-WinSxsCleanupSummary reports CBS pruned/removed counts and explains 0 MB immediate C: delta"

$sumPositive = Format-WinSxsCleanupSummary -ExitCode 3010 -ReclaimedText "1.25 GB" -FreeDeltaBytes ([int64]1342177280) -CbsSummary $cbsParsed -SystemDriveLabel "C:"
Assert-True (
    ($sumPositive.LogMessage -match 'ExitCode: 3010') -and
    ($sumPositive.LogMessage -match 'reboot required to finish reclaiming space') -and
    ($sumPositive.LogMessage -match 'System drive space reclaimed: 1\.25 GB')
) "Format-WinSxsCleanupSummary reports reclaimed space and reboot requirement on exit code 3010"

$cbsEmptyParsed = Parse-WinSxsCbsCleanupLines -CbsLines @("2026-12-26 15:00:03, Info CBS Unrelated line")
$sumFallback = Format-WinSxsCleanupSummary -ExitCode 0 -ReclaimedText "0.0 MB (within normal background OS activity)" -FreeDeltaBytes 0 -CbsSummary $cbsEmptyParsed -SystemDriveLabel "C:"
Assert-True (
    (-not $cbsEmptyParsed.FoundSummary) -and
    ($sumFallback.ConsoleMessage -match 'System drive space reclaimed: 0\.0 MB')
) "Format-WinSxsCleanupSummary falls back cleanly when CBS summary lines are absent"

$mockCbsDir = Join-Path $env:TEMP ("windetox_winsxs_cbs_" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $mockCbsDir -Force | Out-Null
try {
    $runStart = Get-Date
    $tsStr = $runStart.AddSeconds(1).ToString("yyyy-MM-dd HH:mm:ss")
    $oldTsStr = $runStart.AddMinutes(-10).ToString("yyyy-MM-dd HH:mm:ss")
    $mockCbsFile = Join-Path $mockCbsDir "CBS.log"
    $mockPersist = Join-Path $mockCbsDir "CbsPersist_20261226150005.log"
    [System.IO.File]::WriteAllText($mockCbsFile, "$oldTsStr, Info CBS Maint: Deepclean: packages pruned: 999`r`n$tsStr, Info CBS Maint: Deepclean: packages pruned: 12`r`n$tsStr, Info CBS Maint: Deepclean: packages removed: 2`r`n$tsStr, Info CBS Scavenge: Completed, disposition: 0X1`r`n", [System.Text.Encoding]::UTF8)
    $directRes = Get-WinSxsCbsCleanupOutcome -StartTime $runStart -StartOffset 0 -CbsLogDir $mockCbsDir
    Assert-True ($directRes.FoundSummary -and ($directRes.PackagesPruned -eq 12) -and ($directRes.PackagesRemoved -eq 2) -and $directRes.ScavengeCompleted) "Get-WinSxsCbsCleanupOutcome reads current-run CBS.log entries and ignores older lines"

    # Simulate CBS.log rotation into CbsPersist_*.log right after cleanup
    [System.IO.File]::WriteAllText($mockCbsFile, "$tsStr, Info CBS Fresh rotated log with no Maint summary`r`n", [System.Text.Encoding]::UTF8)
    [System.IO.File]::WriteAllText($mockPersist, "$tsStr, Info CBS Maint: Deepclean: packages pruned: 113`r`n$tsStr, Info CBS Maint: Deepclean: packages removed: 1`r`n$tsStr, Info CBS Scavenge: Completed, disposition: 0X1`r`n", [System.Text.Encoding]::UTF8)
    $rotRes = Get-WinSxsCbsCleanupOutcome -StartTime $runStart -StartOffset 5000 -CbsLogDir $mockCbsDir
    Assert-True ($rotRes.FoundSummary -and ($rotRes.PackagesPruned -eq 113) -and ($rotRes.PackagesRemoved -eq 1) -and $rotRes.ScavengeCompleted) "Get-WinSxsCbsCleanupOutcome falls back to rotated CbsPersist_*.log when CBS.log rotates mid-cleanup"
} finally {
    Remove-Item -LiteralPath $mockCbsDir -Recurse -Force -ErrorAction SilentlyContinue
}

$rawScriptText = [System.IO.File]::ReadAllText($scriptPath)
Assert-True (
    ($rawScriptText -match 'Reclaimable Packages: \{2\}') -and
    ($rawScriptText -match 'Get-WinSxsCbsCleanupOutcome') -and
    ($rawScriptText -match 'Format-WinSxsCleanupSummary')
) "Task 5A WinSxS cleanup displays Reclaimable Packages and reports CBS deep-clean/scavenge results"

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

# 8d. Verify new 9-feature helper logic (#1, #2, #3, #4, #5, #6, #9, #11, #12)

# Feature #1: Physical Drive SMART, SSD Wear & Temperature Evaluation
$drvHealthy = Evaluate-PhysicalDriveHealth -FriendlyName "Samsung NVMe" -BusType "NVMe" -MediaType "SSD" -HealthStatus "Healthy" -OperationalStatus "OK" -PredictFailure $false -Wear 14 -Temperature 42 -ReadErrorsUncorrected 0 -WriteErrorsUncorrected 0 -IsVirtual $false
Assert-True (-not $drvHealthy.IsWarning -and $drvHealthy.Summary -match 'Temp=42C, Wear=14%') "Evaluate-PhysicalDriveHealth passes healthy NVMe SSD"

$drvCimNumeric = Evaluate-PhysicalDriveHealth -FriendlyName "CIM Fallback SSD" -BusType "NVMe" -MediaType "SSD" -HealthStatus "0" -OperationalStatus "2" -Wear 255 -Temperature 255 -IsVirtual $false
Assert-True (-not $drvCimNumeric.IsWarning -and $drvCimNumeric.HealthStatus -eq "Healthy") "Evaluate-PhysicalDriveHealth normalizes raw CIM numeric codes and ignores 0xFF (255) unpopulated registers"

$drvWorn = Evaluate-PhysicalDriveHealth -FriendlyName "Aged SSD" -BusType "SATA" -MediaType "SSD" -HealthStatus "Healthy" -OperationalStatus "OK" -Wear 93 -Temperature 39 -IsVirtual $false
Assert-True ($drvWorn.IsWarning -and ($drvWorn.Issues -join ";") -match 'Wear=93%') "Evaluate-PhysicalDriveHealth warns when SSD wear >= 90%"

$drvHot = Evaluate-PhysicalDriveHealth -FriendlyName "Hot NVMe" -BusType "NVMe" -MediaType "SSD" -HealthStatus "Healthy" -OperationalStatus "OK" -Wear 10 -Temperature 77 -IsVirtual $false
Assert-True ($drvHot.IsWarning -and ($drvHot.Issues -join ";") -match 'Temperature=77C') "Evaluate-PhysicalDriveHealth warns when drive temperature >= 75C"

$drvUnc = Evaluate-PhysicalDriveHealth -FriendlyName "MediaErr HDD" -BusType "SATA" -MediaType "HDD" -HealthStatus "Healthy" -OperationalStatus "OK" -ReadErrorsUncorrected 2 -WriteErrorsUncorrected 0 -IsVirtual $false
Assert-True ($drvUnc.IsWarning -and ($drvUnc.Issues -join ";") -match 'UncorrectedErrors=2') "Evaluate-PhysicalDriveHealth warns on non-zero uncorrected media errors"

$drvPred = Evaluate-PhysicalDriveHealth -FriendlyName "Failing SSD" -BusType "NVMe" -MediaType "SSD" -HealthStatus "Healthy" -OperationalStatus "OK" -PredictFailure $true -IsVirtual $false
Assert-True ($drvPred.IsWarning -and ($drvPred.Issues -join ";") -match 'PredictFailure=True') "Evaluate-PhysicalDriveHealth warns on WMI SMART PredictFailure"

$drvVirt = Evaluate-PhysicalDriveHealth -FriendlyName "Msft Virtual Disk" -BusType "File Backed Virtual" -MediaType "SSD" -HealthStatus "Healthy" -OperationalStatus "OK" -PredictFailure $true -Wear $null -Temperature $null -IsVirtual $true
Assert-True (-not $drvVirt.IsWarning -and $drvVirt.IsVirtual) "Evaluate-PhysicalDriveHealth exempts virtual VHDX disks from missing/controller SMART false positives"

# Feature #2: Multi-Profile SID Discovery (Local/AD + Entra S-1-12-1-*) & Path Deduplication
$profTestRoot = Join-Path $env:TEMP ("windetox_proftest_" + [guid]::NewGuid().ToString("N"))
$profAlice    = Join-Path $profTestRoot "Alice"
$profEntra    = Join-Path $profTestRoot "EntraBob"
$profJunc     = Join-Path $profTestRoot "JunctionUser"
New-Item -ItemType Directory -Path $profAlice -Force | Out-Null
New-Item -ItemType Directory -Path $profEntra -Force | Out-Null
cmd.exe /c "mklink /J `"$profJunc`" `"$profAlice`"" | Out-Null
try {
    $elLocal   = Test-IsEligibleUserProfileEntry -Sid "S-1-5-21-100-200-300-1001" -RawProfilePath $profAlice -Special 0
    $elEntra   = Test-IsEligibleUserProfileEntry -Sid "S-1-12-1-111111-222222-333333-444444" -RawProfilePath $profEntra -Special 0
    $elSys     = Test-IsEligibleUserProfileEntry -Sid "S-1-5-18" -RawProfilePath $profAlice -Special 0
    $elSpec    = Test-IsEligibleUserProfileEntry -Sid "S-1-5-21-100-200-300-1001" -RawProfilePath $profAlice -Special 1
    $elWinDir  = Test-IsEligibleUserProfileEntry -Sid "S-1-5-21-100-200-300-1002" -RawProfilePath (Join-Path $env:SystemRoot "ServiceProfiles\LocalService") -Special 0
    $elReparse = Test-IsEligibleUserProfileEntry -Sid "S-1-5-21-100-200-300-1003" -RawProfilePath $profJunc -Special 0
    Assert-True (
        $elLocal.Eligible -and $elEntra.Eligible -and
        (-not $elSys.Eligible) -and (-not $elSpec.Eligible) -and
        (-not $elWinDir.Eligible) -and (-not $elReparse.Eligible)
    ) "Test-IsEligibleUserProfileEntry accepts S-1-5-21-* and Entra S-1-12-1-* while rejecting system/special/Windows/reparse profiles"

    $mockProfs = @(
        [PSCustomObject]@{ ProfilePath = $profAlice; ProfileName = "Alice";    IsActiveUser = $true  },
        [PSCustomObject]@{ ProfilePath = $profAlice.ToUpperInvariant(); ProfileName = "ALICE"; IsActiveUser = $true },
        [PSCustomObject]@{ ProfilePath = $profEntra; ProfileName = "EntraBob"; IsActiveUser = $false }
    )
    $liveProfiles = @(Get-LocalUserProfileRoots)
    Assert-True ($liveProfiles.Count -ge 1) "Get-LocalUserProfileRoots returns at least 1 profile cleanly in $($PSVersionTable.PSEdition) $($PSVersionTable.PSVersion)"

    $sweepTargetParams = @{
        Profiles            = $mockProfs
        CurrentEnvTemp      = Join-Path $profAlice "AppData\Local\Temp"
        CurrentLocalAppData = Join-Path $profAlice "AppData\Local"
        SystemRootPath      = "C:\Windows"
        ProgramDataPath     = "C:\ProgramData"
        Cutoff24h           = $cutoff
    }
    $builtTargets = @(Build-MultiProfileTempSweepTargets @sweepTargetParams)
    $aliceWg = $builtTargets | Where-Object { $_.Path -ieq (Join-Path $profAlice "AppData\Local\Temp\WinGet") }
    $bobWg   = $builtTargets | Where-Object { $_.Path -ieq (Join-Path $profEntra "AppData\Local\Temp\WinGet") }
    $aliceTmpMatches = @($builtTargets | Where-Object { $_.Path -ieq (Join-Path $profAlice "AppData\Local\Temp") })
    Assert-True (
        ($aliceTmpMatches.Count -eq 1) -and
        ($null -ne $aliceWg -and $null -eq $aliceWg.OlderThan) -and
        ($null -ne $bobWg -and $null -ne $bobWg.OlderThan)
    ) "Build-MultiProfileTempSweepTargets deduplicates paths case-insensitively and applies 24h WinGet cutoff to secondary profiles"
} finally {
    cmd.exe /c "rmdir `"$profJunc`"" 2>$null | Out-Null
    Remove-Item -LiteralPath $profTestRoot -Recurse -Force -ErrorAction SilentlyContinue
}

# Feature #3: Fast-Startup Kernel Uptime Assessment (14-day threshold, PS 5.1 & PS 7 compatible)
$refNow = Get-Date
$upClean = Get-KernelUptimeAssessment -LastBootUpTime $refNow.AddDays(-4.5) -ReferenceTime $refNow -ThresholdDays 14 -LastBootType 1
$upStale = Get-KernelUptimeAssessment -LastBootUpTime $refNow.AddDays(-16.2) -ReferenceTime $refNow -ThresholdDays 14 -LastBootType 1
$upNull  = Get-KernelUptimeAssessment -LastBootUpTime $null -ReferenceTime $refNow -ThresholdDays 14
Assert-True (
    $upClean.Available -and (-not $upClean.ExceedsThreshold) -and ($upClean.RebootReason -eq "") -and $upClean.IsFastStartupBoot -and
    $upStale.ExceedsThreshold -and ($upStale.WholeDays -eq 16) -and ($upStale.RebootReason -match '16 days') -and
    (-not $upNull.Available) -and (-not $upNull.ExceedsThreshold)
) "Get-KernelUptimeAssessment enforces 14-day Fast Startup kernel uptime threshold cleanly"

# Feature #4: SystemRestore CreationTime DMTF & DateTime parser + Windows 11 VSS/swprv service check
$dmtfParsed = ConvertFrom-SystemRestoreCreationTime -RawCreationTime "20261214120000.000000-000"
$dtDirect   = ConvertFrom-SystemRestoreCreationTime -RawCreationTime ([datetime]"2026-12-14T12:00:00")
Assert-True (($dmtfParsed -is [datetime]) -and ($dmtfParsed.Year -eq 2026) -and ($dtDirect -is [datetime])) "ConvertFrom-SystemRestoreCreationTime parses both WMI DMTF strings and DateTime objects"
$srFnText = ($fnDefs | Where-Object { $_.Name -eq "Invoke-PreRunSystemRestorePoint" } | Select-Object -First 1).Extent.Text
Assert-True (
    ($srFnText -notmatch 'srservice') -and
    ($srFnText -match '"VSS"') -and ($srFnText -match '"swprv"') -and
    ($null -ne (Get-Service -Name "VSS" -ErrorAction SilentlyContinue)) -and
    ($null -ne (Get-Service -Name "swprv" -ErrorAction SilentlyContinue))
) "Invoke-PreRunSystemRestorePoint checks real Windows 11 shadow copy services (VSS, swprv) and not legacy XP srservice"
$srOk     = Classify-SystemRestoreCreateOutcome -ReturnValue 0 -Description "WinDetox Pre-Maintenance"
$srSkipRv = Classify-SystemRestoreCreateOutcome -ReturnValue 1058
$srSkipEx = Classify-SystemRestoreCreateOutcome -ExceptionMessage "The service cannot be started, either because it is disabled or because it has no enabled devices associated with it. " -HResult -2146233088
$srSkipHr = Classify-SystemRestoreCreateOutcome -ExceptionMessage "Localized error" -CimErrorCode ([uint32]2147943458)
$srWarnEx = Classify-SystemRestoreCreateOutcome -ExceptionMessage "VSS writer timed out" -HResult -2147212542
Assert-True (
    ($srOk.Status -eq "Success") -and
    ($srSkipRv.Status -eq "Skipped") -and
    ($srSkipEx.Status -eq "Skipped") -and
    ($srSkipHr.Status -eq "Skipped") -and
    ($srWarnEx.Status -eq "Warning")
) "Classify-SystemRestoreCreateOutcome classifies disabled System Protection (1058 / 0x80070422 / no enabled devices) as Skipped instead of Warning"
Initialize-SystemRestoreNativeHelper
Assert-True ($null -ne ("WinDetoxSystemRestoreNative" -as [type])) "Initialize-SystemRestoreNativeHelper compiles in-process srclient.dll!SRSetRestorePointW P/Invoke cleanly"
Assert-True ($srFnText -match 'WinDetoxSystemRestoreNative' -and $srFnText -match 'Get-RecentSystemRestorePoint') "Invoke-PreRunSystemRestorePoint uses in-process srclient.dll!SRSetRestorePointW and Event ID 8194 throttle lookup"

# Feature #6: Device Manager PnP Error Code Classifier
$mockPnp = @(
    [PSCustomObject]@{ Name = "Healthy GPU";       PNPClass = "Display"; ConfigManagerErrorCode = 0;  DeviceID = "PCI\GPU" },
    [PSCustomObject]@{ Name = "Unplugged USB Hub"; PNPClass = "USB";     ConfigManagerErrorCode = 45; DeviceID = "USB\HUB" },
    [PSCustomObject]@{ Name = "Disabled Webcam";   PNPClass = "Camera";  ConfigManagerErrorCode = 22; DeviceID = "USB\CAM" }
)
$pnpNoWarn = Classify-PnpDeviceErrors -Devices $mockPnp
Assert-True ((-not $pnpNoWarn.HasWarnings) -and (-not $pnpNoWarn.NeedsReboot) -and ($pnpNoWarn.IgnoredPhantomCount -eq 1) -and ($pnpNoWarn.DisabledDevices.Count -eq 1)) "Classify-PnpDeviceErrors ignores Code 45 phantom devices and treats Code 22 user-disabled devices as info-only"

$mockPnpFaults = $mockPnp + @(
    [PSCustomObject]@{ Name = "Pending Firmware";  PNPClass = "Firmware"; ConfigManagerErrorCode = 14; DeviceID = "UEFI\FW" },
    [PSCustomObject]@{ Name = "Unknown PCI Dev";   PNPClass = "System";   ConfigManagerErrorCode = 28; DeviceID = "PCI\UNK" },
    [PSCustomObject]@{ Name = "Faulty Audio";      PNPClass = "Media";    ConfigManagerErrorCode = 43; DeviceID = "HDA\AUD" }
)
$pnpWarn = Classify-PnpDeviceErrors -Devices $mockPnpFaults
Assert-True ($pnpWarn.HasWarnings -and $pnpWarn.NeedsReboot -and ($pnpWarn.RebootDevices.Count -eq 1) -and ($pnpWarn.FaultDevices.Count -eq 2) -and ($pnpWarn.FaultDevices[0].Description -match 'not installed')) "Classify-PnpDeviceErrors flags Code 14 for reboot and maps Code 28/43 hardware/driver faults"

# Feature #9: WMI Repository Verification Evaluator
$wmiOk      = Evaluate-WinmgmtVerifyResult -TimedOut $false -ExitCode 0 -OutputText "WMI repository is consistent"
$wmiBadExit = Evaluate-WinmgmtVerifyResult -TimedOut $false -ExitCode 1 -OutputText "Repository check failed"
$wmiBadDe   = Evaluate-WinmgmtVerifyResult -TimedOut $false -ExitCode 0 -OutputText "Das WMI-Repository ist inkonsistent"
$wmiBadNs   = Evaluate-WinmgmtVerifyResult -TimedOut $false -ExitCode 0 -OutputText "WMI repository is consistent" -NamespaceProbeErrors @("root/cimv2:Win32_OperatingSystem failed (0x8004100E)")
$wmiTimeout = Evaluate-WinmgmtVerifyResult -TimedOut $true  -ExitCode -1 -OutputText ""
Assert-True (
    ($wmiOk.IsConsistent -and (-not $wmiOk.NeedsSalvage) -and (-not $wmiOk.HasWarning)) -and
    ((-not $wmiBadExit.IsConsistent) -and $wmiBadExit.NeedsSalvage) -and
    ((-not $wmiBadDe.IsConsistent) -and $wmiBadDe.NeedsSalvage) -and
    ((-not $wmiBadNs.IsConsistent) -and $wmiBadNs.NeedsSalvage) -and
    ($wmiTimeout.IsConsistent -and (-not $wmiTimeout.NeedsSalvage) -and $wmiTimeout.HasWarning)
) "Evaluate-WinmgmtVerifyResult combines functional namespace probes, exit codes, and localized output cleanly"

# Feature #11: Abandoned BITS Job Filter & Safe Print Spooler Sweep
Assert-True (Test-IsAbandonedBitsJob -JobState "Error" -Timestamp $refNow.AddHours(-30) -ReferenceTime $refNow) "Test-IsAbandonedBitsJob flags >24h Error job"
Assert-True (Test-IsAbandonedBitsJob -JobState "TransientError" -Timestamp $refNow.AddHours(-26) -ReferenceTime $refNow) "Test-IsAbandonedBitsJob flags >24h TransientError job"
Assert-True (-not (Test-IsAbandonedBitsJob -JobState "TransientError" -Timestamp $refNow.AddHours(-3) -ReferenceTime $refNow)) "Test-IsAbandonedBitsJob preserves <24h TransientError job"
Assert-True (-not (Test-IsAbandonedBitsJob -JobState "Transferring" -Timestamp $refNow.AddHours(-96) -ReferenceTime $refNow)) "Test-IsAbandonedBitsJob never touches active Transferring job"
Assert-True (-not (Test-IsAbandonedBitsJob -JobState "Suspended" -Timestamp $refNow.AddHours(-48) -ReferenceTime $refNow)) "Test-IsAbandonedBitsJob preserves <7d Suspended job"
Assert-True (Test-IsAbandonedBitsJob -JobState "Suspended" -Timestamp $refNow.AddDays(-8) -ReferenceTime $refNow) "Test-IsAbandonedBitsJob flags >7d Suspended job"

$mockSpoolDir = Join-Path $env:TEMP ("windetox_spooltest_" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $mockSpoolDir -Force | Out-Null
$oldSpl    = Join-Path $mockSpoolDir "00001.SPL"
$recentShd = Join-Path $mockSpoolDir "00002.SHD"
$otherFile = Join-Path $mockSpoolDir "keep.dat"
[System.IO.File]::WriteAllBytes($oldSpl,    (New-Object byte[] 2048))
[System.IO.File]::WriteAllBytes($recentShd, (New-Object byte[] 512))
[System.IO.File]::WriteAllBytes($otherFile, (New-Object byte[] 256))
(Get-Item -LiteralPath $oldSpl).LastWriteTime    = $refNow.AddHours(-48)
(Get-Item -LiteralPath $recentShd).LastWriteTime = $refNow.AddMinutes(-15)
(Get-Item -LiteralPath $otherFile).LastWriteTime = $refNow.AddHours(-72)
try {
    $spRes = Invoke-StalePrintSpoolerCleanup -SpoolFolder $mockSpoolDir -OlderThan $refNow.AddHours(-24)
    Assert-True (
        ($spRes.DeletedFiles -eq 1) -and
        (-not (Test-Path -LiteralPath $oldSpl)) -and
        (Test-Path -LiteralPath $recentShd) -and
        (Test-Path -LiteralPath $otherFile) -and
        (-not $spRes.SpoolerCycled) -and
        ($spRes.ActiveRecentFiles -eq 1)
    ) "Invoke-StalePrintSpoolerCleanup deletes >24h .SPL file while preserving recent print job and keeping Spooler running"
} finally {
    Remove-Item -LiteralPath $mockSpoolDir -Recurse -Force -ErrorAction SilentlyContinue
}

# Feature #12: WSL2 Lxss Extended-Path Normalizer, Appliance Tagging, & diskpart Script Builder
$wslDocker = ConvertTo-WslDistroRecord -DistroGuid "{1}" -DistroName "docker-desktop" -RawBasePath "\\?\C:\Users\ThMJ\AppData\Local\Docker\wsl\main" -Version 2
$wslUbuntu = ConvertTo-WslDistroRecord -DistroGuid "{2}" -DistroName "Ubuntu-24.04" -RawBasePath "C:\Users\ThMJ\AppData\Local\wsl\{2}" -Flags 8 -Version 1
$wslOtherUser = ConvertTo-WslDistroRecord -DistroGuid "{3}" -DistroName "Debian" -RawBasePath "%LOCALAPPDATA%\Packages\Debian\LocalState" -Version 2 -OwnerProfilePath "C:\Users\Alice"
Assert-True (
    ($wslDocker.BasePath -eq "C:\Users\ThMJ\AppData\Local\Docker\wsl\main") -and
    ($wslDocker.VhdxPath -eq "C:\Users\ThMJ\AppData\Local\Docker\wsl\main\ext4.vhdx") -and
    $wslDocker.IsAppliance -and $wslDocker.IsWsl2 -and
    (-not $wslUbuntu.IsAppliance) -and $wslUbuntu.IsWsl2 -and
    ($wslOtherUser.VhdxPath -eq "C:\Users\Alice\AppData\Local\Packages\Debian\LocalState\ext4.vhdx")
) "ConvertTo-WslDistroRecord strips \\?\ prefix, resolves ext4.vhdx, tags appliance distros, and expands secondary-user %LOCALAPPDATA%"

# 8e. Verify BL-23 stability helpers (Get-LocalizedYesChar, UTF-8 Write-Log)
Assert-True (
    ((Get-LocalizedYesChar -TwoLetterIso "en") -eq "Y") -and
    ((Get-LocalizedYesChar -TwoLetterIso "da") -eq "J") -and
    ((Get-LocalizedYesChar -TwoLetterIso "de") -eq "J") -and
    ((Get-LocalizedYesChar -TwoLetterIso "fr") -eq "O") -and
    ((Get-LocalizedYesChar -TwoLetterIso "es") -eq "S")
) "Get-LocalizedYesChar maps Windows UI locales (en/da/de/fr/es) to chkdsk confirmation keys"

$wslArgsGuid = Format-WslExecArguments -DistroGuid "{3a1cd560-5abd-48da-9189-7c39fffeca2e}" -DistroName "Ubuntu-24.04" -PosixCommand "echo ok"
$wslArgsName = Format-WslExecArguments -DistroGuid "" -DistroName "Ubuntu-24.04" -PosixCommand "echo ok"
$wslTermArg  = Format-WslTerminateArguments -DistroName "Ubuntu-24.04"
Assert-True (
    ($wslArgsGuid -eq '--distribution-id {3a1cd560-5abd-48da-9189-7c39fffeca2e} -u root -e sh -c "echo ok"') -and
    ($wslArgsName -eq '-d Ubuntu-24.04 -u root -e sh -c "echo ok"') -and
    ($wslTermArg  -eq '--terminate Ubuntu-24.04')
) "Format-WslExecArguments & Format-WslTerminateArguments avoid quoted -d/--terminate bug in WSL 3.x"

$dpCompact = Build-DiskpartCompactScript -VhdxPath "\\?\C:\WSL\Ubuntu\ext4.vhdx"
$dpDetach  = Build-DiskpartCompactScript -VhdxPath "C:\WSL\Ubuntu\ext4.vhdx" -DetachOnly
Assert-True (
    ($dpCompact -match 'select vdisk file="C:\\WSL\\Ubuntu\\ext4\.vhdx"') -and
    ($dpCompact -match 'attach vdisk readonly') -and
    ($dpCompact -match 'compact vdisk') -and
    ($dpCompact -match 'detach vdisk') -and
    ($dpDetach -notmatch 'compact vdisk') -and ($dpDetach -match 'detach vdisk')
) "Build-DiskpartCompactScript strips \\?\ and emits readonly attach/compact/detach commands"

# 9. Verify script wiring, get.ps1 launcher, README.md / LICENSE / workflow invariants, zero legacy brand strings, and zero em-dashes
$getPath   = Join-Path $repoRoot "get.ps1"
$rawScript = [System.IO.File]::ReadAllText($scriptPath)
Assert-True ($rawScript -notmatch "[^\x09\x0A\x0D\x20-\x7E]") "windetox.ps1 is 100% pure ASCII"
Assert-True ($rawScript -notmatch 'NativeVHDX|Test-IsNativeVhdxBoot|Test-IsFeatureUpgradeUpdate') "Zero NativeVHDX boot references in windetox.ps1"
Assert-True ($rawScript -notmatch 'TickCount64|Checkpoint-Computer|Optimize-VHD') "Zero PS7-only or Hyper-V Pro-only cmdlets (TickCount64, Checkpoint-Computer, Optimize-VHD) in windetox.ps1"
Assert-True ($rawScript -match 'Invoke-WinmgmtCommandWithTimeout\s+-Arguments\s+"\/salvagerepository"\s+-TimeoutSeconds\s+300' -and $rawScript -notmatch 'Arguments\s+"\/resetrepository"') "Phase 4B wires bounded 5m winmgmt /salvagerepository and never runs destructive /resetrepository"
Assert-True ($rawScript -match 'Invoke-DefenderQuickScanWithTimeout\s+-TimeoutSeconds\s+900' -and $rawScript -match 'Resolve-DefenderMpCmdRunPath') "Task 6D wires 15m bounded Defender Quick Scan and shared Resolve-DefenderMpCmdRunPath"
Assert-True ($rawScript -match 'Docker Desktop' -and $rawScript -match 'com\.docker\.backend' -and $rawScript -match 'FileShare\]::None') "WSL2 VHDX compaction guards active Docker Desktop sessions and verifies exclusive FileShare.None handle"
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
Assert-True ($rawScript -match '\$ProgressPreference\s*=\s*"SilentlyContinue"') "Script suppresses native PowerShell progress bars globally so failed CIM cmdlets cannot corrupt terminal output"
Assert-True ($rawScript -match 'Write-Host "WinDetox\$VersionBadge" -ForegroundColor Cyan -NoNewline' -and $rawScript -match ' - Update & Maintenance Script for Windows 11' -and $rawScript -notmatch '\$BannerBorder') "Startup header renders on a single compact line (keeping PowerShell runtime in window title only)"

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

# 9c. Verify BL-23 hardening wiring invariants (Findings #1-#9)
Assert-True ($rawScript -match 'AppendAllText\(\$LogFile' -and $rawScript -match '\$script:WinDetoxUtf8NoBom') "Write-Log writes explicit UTF-8 without BOM across PS 5.1 and PS 7"
Assert-True ($rawScript -match '\$taskWakeLockAcquired\s*=\s*Enable-UnattendedWakeLock') "Invoke-MaintenanceTask holds a scoped wake lock for Phase 4 repairs"
$idxWmiTask = $rawScript.IndexOf('Invoke-MaintenanceTask -TaskName "WMI & Core Services Check"')
$idxDevTask = $rawScript.IndexOf('Invoke-MaintenanceTask -TaskName "Device Manager Error Check"')
Assert-True ($idxWmiTask -gt 0 -and $idxDevTask -gt $idxWmiTask) "WMI & Core Services Check executes before Device Manager Error Check in System Health"
Assert-True ($rawScript -match 'Device Manager CIM query \(Win32_PnpEntity\) failed' -and $rawScript -match 'Get-DefenderStatusSafe' -and $rawScript -match '\$BeforeAppx\.Count -gt 0 -and \$AfterAppx\.Count -gt 0') "WMI/Device Manager degradation, shared Defender CIM status helper, and Store empty-snapshot diff guard are wired"
Assert-True ($rawScript -match '\$wslUpdTimeoutSec\s*=\s*600' -and $rawScript -match '\$dismCleanTimedOut' -and $rawScript -match '\$scanTimedOut' -and $rawScript -match 'PowerShell/releases/latest') "Bounded timeouts for WSL/DISM/PS7 Winget bootstrap and GitHub redirect fallback for PS7 MSI are wired"
Assert-True ($rawScript -match '\$registeredTask\.Stop\(0\)' -and $rawScript -match '\$dpStarted -and \(-not \$dpCleanComplete\)') "finally blocks stop user-scope WinGet tasks and detach interrupted WSL2 VHDXs"
Assert-True ($rawScript -match 'Interactive checklist unavailable in this terminal host' -and $rawScript -match 'Get-LocalizedYesChar' -and $rawScript -match 'BootExecute') "Show-MaintenanceMenu Read-Host fallback and locale-safe BootExecute chkdsk verification are wired"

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
Assert-True ($rawWorkflow -notmatch '(?m)`\s*$') "Zero trailing backtick line continuations in .github\workflows\release.yml"

foreach ($psCheckFile in @("windetox.ps1", "get.ps1", "tests\verify_windetox.ps1")) {
    $psCheckFull = Join-Path $repoRoot $psCheckFile
    $chkTokens = $null
    $chkErrors = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile($psCheckFull, [ref]$chkTokens, [ref]$chkErrors)
    $lcTokens = @($chkTokens | Where-Object { $_.Kind -eq [System.Management.Automation.Language.TokenKind]::LineContinuation })
    Assert-True ($lcTokens.Count -eq 0) "Zero backtick line continuations in $psCheckFile (found: $($lcTokens.Count))"
}

# PowerShell code-quality invariants & helper unit tests (BL-26)
$helpContent = $ast.GetHelpContent()
Assert-True (
    ($null -ne $helpContent) -and
    ($helpContent.Parameters.ContainsKey("SKIPBOOTSTRAP")) -and
    ($helpContent.Parameters.ContainsKey("SKIPPWSHHANDOFF")) -and
    ($helpContent.Parameters.ContainsKey("LOGFILEPATH")) -and
    ($helpContent.Parameters.ContainsKey("SIMULATEMISSINGPREREQS")) -and
    ($rawScript -match '\[CmdletBinding\(\)\]')
) "Top-level comment-based help documents all script parameters with [CmdletBinding()]"

$runnerFnAst = $fnDefs | Where-Object { $_.Name -eq "New-WingetUserRunnerScript" } | Select-Object -First 1
Assert-True (
    ($null -ne $runnerFnAst) -and
    ($runnerFnAst.Extent.Text -match "@'\r?\n") -and
    ($runnerFnAst.Extent.Text -notmatch '`\$')
) "New-WingetUserRunnerScript uses literal single-quoted here-string with zero escaped backtick variables"

$genRunner = New-WingetUserRunnerScript -WingetPath "C:\O'Brien\winget.exe" -WingetArgs 'upgrade --all --scope $user' -OutLogPath "C:\Temp\out.txt" -ExitCodePath "C:\Temp\exit.txt"
$genTokens = $null
$genErrors = $null
$null = [System.Management.Automation.Language.Parser]::ParseInput($genRunner, [ref]$genTokens, [ref]$genErrors)
Assert-True (
    ($genErrors.Count -eq 0) -and
    ($genRunner -match "C:\\O''Brien\\winget\.exe") -and
    ($genRunner -match 'upgrade --all --scope \$user')
) "New-WingetUserRunnerScript generates valid AST and preserves single quotes and dollar signs literally"

$bpOk = Invoke-BoundedProcess -FilePath "cmd.exe" -Arguments "/c echo WinDetoxBoundedOK" -TimeoutSeconds 10 -PollIntervalMs 100
Assert-True ((-not $bpOk.TimedOut) -and ($bpOk.ExitCode -eq 0) -and ($bpOk.StdOut.Trim() -eq "WinDetoxBoundedOK")) "Invoke-BoundedProcess captures stdout and exit code cleanly"

$bpTo = Invoke-BoundedProcess -FilePath "cmd.exe" -Arguments "/c ping -n 10 127.0.0.1 >nul" -TimeoutSeconds 1 -PollIntervalMs 150
Assert-True ($bpTo.TimedOut -and ($bpTo.ExitCode -eq -1)) "Invoke-BoundedProcess enforces timeout and terminates hung child process"

$bareEmptyCatches = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CatchClauseAst] }, $true) | Where-Object { $_.Body.Statements.Count -eq 0 -and $_.Body.Extent.Text -match '^\{\s*\}$' })
Assert-True ($bareEmptyCatches.Count -eq 0) "Zero bare uncommented empty catch {} blocks in windetox.ps1 (found: $($bareEmptyCatches.Count))"

$allowedNumericPlusEq = @("nextBeat", "nextBeatSec", "nextHeartbeatSec", "deletedBytes", "addedComponents", "verifiedComponents", "totalFilesDeleted", "totalBytesDeleted", "totalLockedSkipped", "totalReparseSkipped", "totalReclaimed", "script:usoFoundCount")
$nonNumericPlusEq = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Operator -eq 'PlusEquals' }, $true) | Where-Object {
    $varName = $_.Left.Extent.Text.TrimStart('$')
    $allowedNumericPlusEq -notcontains $varName
})
Assert-True ($nonNumericPlusEq.Count -eq 0) "Zero array += reallocations in windetox.ps1 (found: $($nonNumericPlusEq.Count))"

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
