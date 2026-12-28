# WinDetox

**Zero-Bloat Update & Maintenance Script for Windows 11**

Zero-bloat, zero-third-party-module Windows 11 Update & Maintenance TUI using 100% built-in Windows APIs (OS + Drivers + Defender + Store + Office 365 + Dual-Scope WinGet + Safe Cleanup & Health).

---

## 0. Usage

Use this script when your Grandpa or mother-in-law hands you their Windows laptop, complaining that it is slow and saying *"you are so clever with computers, can you take a quick look while you are here?"*

Well, just run this script, reboot - repeat until everything is green. Then hand the laptop back `:-)`

---

## Quick Launch & Download

WinDetox can be audited and run locally from a standalone `.zip` archive (zero remote execution), or launched via a SHA-256-verifying one-liner for quick use on any Windows 11 PC or VM.

### Option 1 - Standalone ZIP Download (Recommended for Auditing / Offline Use)

* **[Download Latest WinDetox (`windetox.zip`)](https://github.com/ThMoJe/windetox/releases/latest/download/windetox.zip)** *(Always points to the newest automated release; contains `windetox.ps1`, `README.md`, and `LICENSE`)*
* Verify file hashes against `SHA256SUMS.txt` or browse all versions on the **[Releases page](https://github.com/ThMoJe/windetox/releases/latest)**.

> **Quick tip before extracting `windetox.zip`:** Right-click the downloaded `windetox.zip` -> **Properties** -> check **Unblock** at the bottom (if shown) -> **OK**, then extract it to a folder. Unblocking the `.zip` file once automatically unblocks `windetox.ps1` inside it.

### Option 2 - Quick Launch (One-Line PowerShell - Fastest Across PCs/VMs)

Right-click the Windows **Start** button -> click **Terminal (Admin)** or **PowerShell**, paste the command below, and press **Enter**:

```powershell
irm "https://windetox.thmoje.com" | iex
```

* **Auditable & fail-closed SHA-256 verification:** `https://windetox.thmoje.com` serves a ~55-line plain-text launcher ([`get.ps1`](get.ps1) - run `irm "https://windetox.thmoje.com"` without `| iex` to read it first). It downloads `windetox.ps1` and `SHA256SUMS.txt` over TLS 1.2 from the latest CI-built GitHub Release, **aborts if the SHA-256 hash does not match**, stages the verified copy in `%LOCALAPPDATA%\WinDetox\`, and writes run logs in that same folder.
* **Direct GitHub fallback** (for networks that only allow `github.com`):
  ```powershell
  irm "https://github.com/ThMoJe/windetox/releases/latest/download/get.ps1" | iex
  ```

---

## 1. Overview

WinDetox is a single-file PowerShell maintenance script (`windetox.ps1`) for Windows 11 (x64 and ARM64). Its purpose is simple: keep Windows, hardware drivers, Microsoft Defender, Microsoft Store apps, Microsoft Office, and WinGet-installed applications up to date, and keep disk storage clean and healthy using only standard tools built into Windows.

There are no third-party cleaner programs, no PowerShell Gallery modules (such as `PSWindowsUpdate`) to install, and no configuration files to manage.

Each run writes a plain-text log file in the same folder as `windetox.ps1` (`%LOCALAPPDATA%\WinDetox\` when launched via the one-liner) named:

```text
<COMPUTERNAME>_WinDetox_Log_<yyyyMMdd-HHmm>.txt
```

---

## 2. Requirements

* **OS:** Windows 11 (64-bit x64 or ARM64)
* **Permissions:** Administrator account (WinDetox requests elevation automatically via UAC)
* **Shell:** Built-in Windows PowerShell 5.1 or PowerShell 7 (`pwsh`)

**Optional first-run prerequisite bootstrap (opt-in only):**
WinDetox never silently downloads or installs prerequisites. Only if WinGet (`Microsoft.DesktopAppInstaller`) or PowerShell 7 (`pwsh`) is missing on a fresh Windows 11 installation, WinDetox detects the system architecture (x64 or ARM64) and prompts for your confirmation before downloading the official signed Microsoft release packages directly from Microsoft's GitHub repositories (`microsoft/winget-cli` and `PowerShell/PowerShell`). If you decline - or if both are already installed - zero prerequisite installers are downloaded and WinDetox runs cleanly on built-in Windows PowerShell 5.1.

---

## 3. How to Run

### Method A - One-Line PowerShell Launch (Fastest)

Open **Terminal** or **PowerShell** and run:

```powershell
irm "https://windetox.thmoje.com" | iex
```

*(No `.zip` extraction, file unblocking, or execution-policy change required. `get.ps1` verifies the SHA-256 hash against `SHA256SUMS.txt` before launching; WinDetox then elevates via UAC and switches to PowerShell 7 if installed.)*

### Method B - Right-click Local `windetox.ps1` in File Explorer

By default on Windows, double-clicking a `.ps1` file opens it in Notepad for safety rather than running it. After extracting `windetox.zip`:

1. If you did not unblock `windetox.zip` before extracting, right-click `windetox.ps1`, click **Properties**, check **Unblock** at the bottom (if shown), and click **OK**.
2. Right-click `windetox.ps1` and select **Run with PowerShell** (or **Run with PowerShell 7** if installed).

*Note:* On a brand-new Windows 11 PC where Microsoft's default script policy is set to `Restricted`, clicking **Run with PowerShell** may flash a window that closes immediately before the script is allowed to start. If that happens, use **Method A**, **Method C**, or **Method D** (all handle execution policy cleanly for that single run).

### Method C - Run Local `windetox.ps1` from Terminal / PowerShell

1. Extract `windetox.ps1` into a permanent folder of your choice.
2. Right-click inside that folder and select **Open in Terminal** (or open PowerShell and `cd` into that folder).
3. Run:

```powershell
powershell -ExecutionPolicy Bypass -File .\windetox.ps1
```

*(`-ExecutionPolicy Bypass` applies only to that single run so you do not need to weaken your system-wide PowerShell execution policy.)*

### Method D - Create a reusable one-click shortcut (Optional)

1. Right-click an empty spot on your Desktop (or inside the WinDetox folder) and select **New > Shortcut**.
2. Enter the following target (adjusting the path to `windetox.ps1`):

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Path\To\windetox.ps1"
```

3. Name the shortcut **WinDetox** and click **Finish**.

---

## 4. Interactive Menu & Execution Flow

WinDetox asks all questions up front in an interactive terminal checklist (TUI), runs all selected tasks completely unattended without blocking mid-run prompts, prints a summary table, and only prompts afterwards if a system repair or restart is recommended.

### Keyboard Controls

| Key | Action |
| :--- | :--- |
| `Up` / `Down` | Move highlight (`PgUp`/`PgDn`/`Home`/`End` scroll on short terminals) |
| `Right` / `Left` (`+` / `-`) | Expand or collapse sub-options and groups |
| `Space` | Toggle the highlighted item or group (works while collapsed or expanded) |
| `A` | Select **All** tasks across all four groups |
| `D` | Restore **Default** selection and fold layout |
| `U` | Select **Updates** group only |
| `N` | Select **None** (uncheck all) |
| `Enter` | Start semi-unattended run immediately |
| `Esc` | Cancel and exit without making changes |

### Default Checklist Layout (`[x]` = on by default, `[ ]` = off by default, `+`/`-` = collapsed/expanded)

![WinDetox Interactive TUI Checklist](assets/tui-menu.png)

Sub-options and `GROUP: Advanced` start collapsed (`+`) so the entire 22-row startup menu fits cleanly inside a standard 30-row terminal window while showing active sub-options inline (press `Right` to expand any `+` row):

```text
- [x] GROUP: Updates
      [x] Pre-Run System Restore Point (24h throttle; skips if protection off)
      [x] Windows Time Sync & Uptime Check (w32tm resync + Fast Startup check)
    + [x] Windows Update (& Other Microsoft Products) [+Drivers, +Latest]
      [x] Microsoft Defender Definitions
      [x] Microsoft Store Updates
      [x] Office 365 Updates
    + [x] 3rd Party App Updates (Winget) [Machine, User]
- [x] GROUP: Disk & Storage
    + [x] Disk Cleanup (cleanmgr.exe - Windows system caches) [+Recycle Bin, +Windows.old]
      [x] Temp, WinGet & Cache Cleanup (all profiles 24h temp + WU/DO cache)
      [x] Stale Print Spooler & BITS Queue Cleanup (>24h stuck jobs)
      [x] SSD Re-TRIM Optimization (internal SSDs & thin VHDXs)
- [x] GROUP: System Health
      [x] Physical Drive SMART, Wear & Temp Check (internal SSDs/HDDs)
      [x] Device Manager Hardware & Driver Error Check (PnP fault codes)
      [x] WMI Repository & Core Services Check (post-run WMI salvage)
      [x] Microsoft Defender Quick Malware Scan (active memory & startup)
      [x] Online NTFS Filesystem Scan (internal NTFS drives)
      [x] DISM Image Check (ScanHealth - repair offered after run)
      [x] System File Checker (SFC /scannow)
+ [ ] GROUP: Advanced (0/4 selected)
```

---

## 5. What Each Task Does (And Why)

* **Pre-Run System Restore Point:**
  Creates a Windows System Restore Point (`WinDetox Pre-Maintenance`) via the native Win32 `srclient.dll` (`SRSetRestorePointW`) API before updates or drivers are installed. Automatically skips in zero seconds if System Protection is turned off on the system drive (never enabling VSS behind your back) or if system drive free space is under 4 GB, and enforces a 24-hour throttle so repeat maintenance passes after a reboot do not waste shadow copy storage.

* **Windows Time Sync & Uptime Check:**
  Synchronizes the system clock via `w32tm.exe` (domain-hierarchy-aware on Active Directory PCs and `/resync /rediscover` on standalone or Entra-joined PCs) so TLS certificate checks for Windows Update, Store, and WinGet do not fail on laptops with drifted clocks. Also checks real kernel uptime via `Win32_OperatingSystem.LastBootUpTime`: because Windows 11 Shutdown uses Fast Startup hibernation by default, a PC can go weeks without a true kernel reload. If real kernel uptime is 14 days or more, WinDetox recommends a full Restart after the summary report.

* **Windows Update (& Other Microsoft Products):**
  Uses the native Windows Update Agent COM API. If Windows Updates are currently paused in Settings, WinDetox automatically resumes them (and leaves them active after finishing). Automatically enables the built-in Microsoft Update catalog (*"Receive updates for other Microsoft products"*) so runtimes such as .NET and Visual C++ Redistributables receive security patches alongside the OS. When the **Drivers & BIOS/UEFI Firmware** sub-toggle is checked, recommended automatic hardware drivers and firmware are included while experimental "Optional" drivers (`BrowseOnly`) are skipped. When the **Get latest & preview updates (opt-in + UsoClient scan)** sub-toggle is checked, WinDetox also enables Windows' *"Get the latest updates as soon as they're available"* setting (`IsContinuousInnovationOptedIn=1`, respecting Group Policy) and triggers a monitored `UsoClient.exe StartInteractiveScan` pass so Windows Update Orchestrator (`UsoSvc`) can pick up and install latest/preview updates delivered through Windows' flighting catalog (`DCat Flighting Prod`) that are not exposed to the public WUA COM API. Respects Group Policy update and driver blocks.

* **Microsoft Defender Definitions:**
  Updates virus and malware definitions in an isolated 90-second bounded process via `MpCmdRun.exe -SignatureUpdate` (with `Update-MpSignature` fallback, or fast-skipping if Windows Update just installed `KB2267602` in the same run). Works even while Windows Updates are paused, and skips automatically if a third-party antivirus has disabled Microsoft Defender.

* **Microsoft Store Updates:**
  Triggers a native Store scan via Windows MDM CIM (`UpdateScanMethod`), checks `Microsoft-Windows-Store/Operational` events (exiting in seconds when zero updates are queued), monitors `InstallService` CPU and `AppXDeploymentServer` events until background updates actually complete, and logs before/after AppX package version changes.

* **Office 365 Updates:**
  Triggers `OfficeC2RClient.exe` and monitors the native Click-to-Run registry state (`ScenarioInstanceID`, `ExecutingScenario`, `LastScenarioResult`, and `VersionToReport`) so WinDetox waits accurately for real multi-process Office updates and logs exact version upgrades. Warns beforehand if Word, Excel, Outlook, or other Office apps are open.

* **3rd Party App Updates (Dual-Scope WinGet):**
  Running `winget upgrade --all` only as Administrator causes many per-user and portable installers to fail or refuse elevation. WinDetox splits WinGet into two clean passes:
  1. **Machine-scope apps (`--scope machine`)** running elevated as Administrator.
  2. **User-scope and portable apps (`--scope user`)** running non-elevated under your standard interactive user token via the Windows Task Scheduler COM API, streaming output live to the console and cleaning up its temporary task entry automatically.
  Both passes compare pending package snapshots before and after to log exact version transitions, and automatically retry individual modified portable packages (such as self-updating CLI tools blocked by WinGet's portable-modification check) with `--force` while keeping installer hash verification intact.

* **Disk Cleanup (`cleanmgr.exe`):**
  Runs Windows Disk Cleanup across standard system cache categories, with explicit sub-toggles for **Recycle Bin** and **Previous Windows Installations (`Windows.old`)**. Forces the deprecated `DownloadsFolder` registry flag to `0` so your Downloads folder is never touched, and logs system drive space freed.

* **Temp, WinGet & Cache Cleanup (All Local User Profiles):**
  Legacy `cleanmgr.exe` often leaves gigabytes of old nested folders behind across user profiles, `%LOCALAPPDATA%\Temp\WinGet`, and Windows Update staging folders. WinDetox performs a safe native multi-profile sweep:
  * Discovers local, domain, Microsoft Account, and Entra ID (`S-1-12-1-*`) user profiles on the PC and deletes unlocked files and empty folders older than 24 hours in each profile's `AppData\Local\Temp`, `CrashDumps`, and Windows Error Reporting (`WER`), plus `C:\Windows\Temp` and `C:\ProgramData\Microsoft\Windows\WER`.
  * Purges finished WinGet installer downloads (immediately for the active user, 24-hour cutoff for other profiles), the Windows Delivery Optimization cache (`Delete-DeliveryOptimizationCache`), and completed Windows Update download staging files (`C:\Windows\SoftwareDistribution\Download`, automatically skipped whenever a Windows Update reboot is pending).
  * Never traverses NTFS junctions or symbolic links, silently skips any file locked by an open program, and reports total disk space reclaimed.

* **Stale Print Spooler & BITS Queue Cleanup:**
  Clears orphaned `.SPL` / `.SHD` / `.TMP` print spooler files older than 24 hours in `C:\Windows\System32\spool\PRINTERS` (cycling the `Spooler` service only when zero active or recent `< 24h` print jobs exist) and removes abandoned Background Intelligent Transfer Service (`BITS`) jobs stuck in `Error` or `TransientError` for over 24 hours (or `Suspended` for over 7 days).

* **SSD Re-TRIM Optimization:**
  Runs `Optimize-Volume -ReTrim` (with `defrag.exe /L` fallback) across internal fixed SSDs and thin-provisioned VHDX volumes after file cleanup and optional WSL2 VHDX compaction complete. Processes virtual/thin VHDX volumes before physical host SSDs so freed blocks propagate cleanly, and automatically skips external USB drives and mechanical hard drives (HDDs).

* **Physical Drive SMART, Wear & Temp Check:**
  Audits internal physical SSDs and HDDs via the native Windows Storage API (`MSFT_PhysicalDisk`, `MSFT_StorageReliabilityCounter`, and WMI `MSStorageDriver_FailurePredictStatus`). Logs drive health, temperature, SSD rated write-endurance wear percentage, and uncorrected media error counters, warning when SSD wear reaches 90%+, temperature reaches 75 C+, uncorrected errors appear, or SMART predicts failure. Automatically excludes USB drives and exempts Hyper-V / virtual VHDX disks from missing-sensor false warnings.

* **Device Manager Hardware & Driver Error Check:**
  Audits Plug and Play (`Win32_PnpEntity`) devices for non-zero `ConfigManagerErrorCode` fault states. Ignores disconnected phantom devices (Code 45), notes intentionally user-disabled devices (Code 22) as informational only, flags devices awaiting a restart (Code 14) for the post-run reboot prompt, and reports broken or missing drivers (such as Code 28 or Code 43) in plain English.

* **WMI Repository & Core Services Check (+ Post-Run WMI Salvage):**
  Probes core Windows 11 CIM namespaces alongside a bounded `winmgmt.exe /verifyrepository` check and verifies mandatory always-on Windows services (`RpcSs`, `DcomLaunch`, `EventLog`, `Winmgmt`, `Schedule`, `CryptSvc`, `Dnscache`, and `mpssvc` with third-party firewall awareness, attempting a one-time self-heal start on stopped `CryptSvc`/`Dnscache`). If WMI repository inconsistency is detected, offers a non-destructive post-run `winmgmt /salvagerepository` menu after the summary report.

* **Microsoft Defender Quick Malware Scan:**
  Runs a bounded 15-minute `MpCmdRun.exe -Scan -ScanType 1` quick scan across active memory, startup locations, and system folders (skipping automatically in zero seconds if a third-party antivirus is active or Defender is in `Passive` mode). Supports pressing `[S]` at any time to skip the scan cleanly without interrupting the rest of the run, and inspects `MSFT_MpThreatDetection` afterwards to flag any detected threats.

* **Online NTFS Filesystem Scan:**
  Runs zero-reboot `Repair-Volume -Scan` across internal fixed NTFS volumes. If any volume requires offline or `SpotFix` repair, WinDetox does not interrupt the run; instead it offers a guided repair menu after the summary report.

* **DISM Image Check & Post-Run Repair Menu:**
  Runs native `dism.exe /ScanHealth` and `/CheckHealth /English` (compatible with both x64 and ARM64 in PowerShell 7), auto-deferring cleanly if a Windows Update reboot is pending. If component store corruption is found, defers SFC and offers a post-run repair menu supporting Windows Update online repair, component cleanup + repair, or repair from a local Windows 11 ISO, WIM, ESD, or folder (with an interactive Windows edition index selector).

* **System File Checker (`SFC /scannow`):**
  Runs `sfc.exe /scannow` and analyzes `[SR]` verification and repair entries directly from `C:\Windows\Logs\CBS\CBS.log` rather than relying on ambiguous SFC process exit codes. Monitors live component verification speed and allows pressing `[S]` during verification to skip slow pre-reboot scans cleanly without terminating the script.

* **WSL Platform & Kernel Update (`Advanced`):**
  Checks whether Windows Subsystem for Linux is installed (skipping cleanly in zero seconds if not present) and runs `wsl.exe --update` with UTF-8 output and before/after WSL and Linux kernel version logging.

* **WSL Distro Package Upgrades (`Advanced`):**
  Discovers registered user WSL distributions (automatically skipping internal container-engine appliance distros such as `docker-desktop`), upgrades installed Linux packages non-interactively (`apt-get`, `dnf`, `apk`, `pacman`, or `zypper`), cleans package caches, and runs `fstrim` inside the distro so freed blocks are ready for VHDX compaction.

* **WSL2 Virtual Disk Compaction (`Advanced`):**
  Reclaims unused host NTFS disk space from sparse WSL2 `ext4.vhdx` virtual disks using built-in `diskpart.exe` (`attach vdisk readonly` / `compact vdisk` / `detach vdisk`), working on both Windows 11 Home and Pro without requiring Hyper-V `Optimize-VHD`. Detects running Docker Desktop sessions so active containers are never forcibly shut down, and runs right before **SSD Re-TRIM Optimization** so freed host SSD blocks are trimmed immediately.

* **WinSxS Component Store Cleanup (`Advanced`):**
  Runs `dism.exe /Online /Cleanup-Image /AnalyzeComponentStore /English` first (with a live progress heartbeat), displays WinSxS store size, backup size, and reclaimable package count, and runs `/StartComponentCleanup` only when Windows reports cleanup is recommended. On completion, parses `CBS.log` (with rotated `CbsPersist_*.log` fallback) to report the exact number of packages pruned/removed alongside system drive space reclaimed.

---

## 6. What WinDetox Intentionally Does Not Do

To stay safe for routine unattended use without breaking logins, app upgrades, personal workflows, or rollback safety nets, WinDetox **never**:

* Deletes web browser passwords, cookies, sessions, history, or caches
* Clears Windows Explorer Recent Files or Taskbar Jump Lists
* Deletes files in your `Downloads` folder
* Wipes `C:\Windows\SoftwareDistribution\DataStore` (your Windows Update history) or `C:\Windows\Installer\$PatchCache$` (which would break future `.msi` / WinGet app upgrades and repairs)
* Deletes protected inbox Windows folders (`IME`, `Help`, `Wallpaper`) that would trigger `DISM` / `SFC` corruption
* Runs `DISM /ResetBase` (which would block uninstalling recent Windows Updates), purges device driver rollback backups, runs destructive `winmgmt /resetrepository`, or silently enables System Protection on drives where you turned it off
* Applies undocumented registry "tweaks", telemetry hacks, or OS debloating

---

## 7. Logs & Summary Statuses

At the end of every run, WinDetox prints a summary table to the screen and appends it to `<COMPUTERNAME>_WinDetox_Log_<yyyyMMdd-HHmm>.txt`:

| Status | Meaning |
| :--- | :--- |
| `Success` | Task completed normally with no unresolved issues. |
| `Skipped` | Task did not apply (for example: Windows Updates are disabled by Group Policy, Office or WSL is not installed, a service is disabled, or you pressed `[S]` to skip a slow pre-reboot SFC scan). |
| `Warning` | Task completed partially or detected an item that needs attention (such as a pending reboot, a still-pending app upgrade, or component store corruption queued for the post-run repair menu). |
| `Failed` | Task encountered an unexpected error; check the log file for the raw error message. |

During unattended execution, WinDetox temporarily disables Console QuickEdit mode so clicking inside the terminal window cannot accidentally pause the run, and restores your original console mode automatically on exit. It also prevents Windows from entering system sleep while unattended tasks are running (allowing the display to dim normally) and uses a single-instance lock so two WinDetox sessions cannot run concurrently.

---

## 8. License

Released under the [MIT License](LICENSE).
