# WinDetox

**Zero-Bloat Update & Maintenance Script for Windows 11**

Zero-bloat, zero-third-party-module Windows 11 Update & Maintenance TUI using 100% built-in Windows APIs (OS + Drivers + Defender + Store + Office 365 + Dual-Scope WinGet + Safe Cleanup & Health).

---

## 0. Usage

Use this script when your Grandpa or mother-in-law hands you their Windows laptop, complaining that it is slow and saying *"you are so clever with computers, can you take a quick look while you are here?"*

Well, just run this script, reboot - repeat until everything is green. Then hand the laptop back `:-)`

---

## Quick Launch & Download

### Quick Launch (One-Line PowerShell - Fastest)

Right-click the Windows **Start** button -> click **Terminal (Admin)** or **PowerShell**, paste the command below, and press **Enter**:

```powershell
irm "https://windetox.thmoje.com" | iex
```

* **Auditable & verified:** `https://windetox.thmoje.com` serves a ~55-line plain-text bootstrapper ([`get.ps1`](get.ps1) - run `irm "https://windetox.thmoje.com"` without `| iex` to inspect it first). It downloads `windetox.ps1` and `SHA256SUMS.txt` from the latest CI-verified GitHub Release, **verifies the SHA-256 checksum** before running a single line, stages `windetox.ps1` in `%LOCALAPPDATA%\WinDetox\`, and saves run logs in that same folder.
* **Direct GitHub fallback** (for networks that only allow `github.com`):
  ```powershell
  irm "https://github.com/ThMoJe/windetox/releases/latest/download/get.ps1" | iex
  ```

### Standalone ZIP Download (Offline / Portable Copy)

* **[Download Latest WinDetox (`windetox.zip`)](https://github.com/ThMoJe/windetox/releases/latest/download/windetox.zip)** *(Always points to the newest automated release)*
* Or browse all versions and `SHA256SUMS.txt` checksums on the **[Releases page](https://github.com/ThMoJe/windetox/releases/latest)**.

> **Quick tip before extracting `windetox.zip`:** Right-click the downloaded `windetox.zip` -> **Properties** -> check **Unblock** at the bottom (if shown) -> **OK**, then extract it to a folder. Unblocking the `.zip` file once automatically unblocks `windetox.ps1` inside it.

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

**First-run bootstrap:**
If WinGet (Microsoft App Installer) or PowerShell 7 is missing on a fresh Windows 11 installation, WinDetox detects the system architecture (x64 or ARM64), offers to download and install the official signed Microsoft packages from GitHub, and switches the active window in-place to PowerShell 7. You can also choose to skip and continue in built-in Windows PowerShell 5.1.

---

## 3. How to Run

### Method A - One-Line PowerShell Launch (Recommended)

Open **Terminal** or **PowerShell** and run:

```powershell
irm "https://windetox.thmoje.com" | iex
```

*(No `.zip` extraction, file unblocking, or execution-policy change required. WinDetox elevates via UAC and switches to PowerShell 7 automatically.)*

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
| `Up` / `Down` | Move highlight |
| `Space` | Toggle the highlighted item or group |
| `A` | Select **All** tasks across all four groups |
| `D` | Restore **Default** selection (Updates, Disk & Storage, System Health) |
| `U` | Select **Updates** group only |
| `N` | Select **None** (uncheck all) |
| `Enter` | Start semi-unattended run immediately |
| `Esc` | Cancel and exit without making changes |

### Default Checklist Layout (`[x]` = on by default, `[ ]` = off by default)

![WinDetox Interactive TUI Checklist](assets/tui-menu.png)

---

## 5. What Each Task Does (And Why)

* **Windows Update (& Other Microsoft Products):**
  Uses the native Windows Update Agent COM API. Automatically enables the built-in Microsoft Update catalog (*"Receive updates for other Microsoft products"*) so runtimes such as .NET and Visual C++ Redistributables receive security patches alongside the OS. When the **Drivers & BIOS/UEFI Firmware** sub-toggle is checked, recommended automatic hardware drivers and firmware are included while experimental "Optional" drivers (`BrowseOnly`) are skipped. Respects paused updates and Group Policy driver blocks.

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

* **Temp, WinGet & Cache Cleanup:**
  Legacy `cleanmgr.exe` often leaves gigabytes of old nested folders behind in `%TEMP%`, `%LOCALAPPDATA%\Temp\WinGet`, and Windows Update staging folders. WinDetox performs a safe native sweep:
  * Deletes unlocked files and empty folders older than 24 hours in User `TEMP`, `C:\Windows\Temp`, `CrashDumps`, and Windows Error Reporting (`WER`), protecting active session files from currently running programs.
  * Immediately purges finished WinGet installer downloads, the Windows Delivery Optimization cache (`Delete-DeliveryOptimizationCache`), and completed Windows Update download staging files (`C:\Windows\SoftwareDistribution\Download`, automatically skipped whenever a Windows Update reboot is pending).
  * Never traverses NTFS junctions or symbolic links, silently skips any file locked by an open program, and reports total disk space reclaimed.

* **SSD Re-TRIM Optimization:**
  Runs `Optimize-Volume -ReTrim` (with `defrag.exe /L` fallback) across internal fixed SSDs and thin-provisioned VHDX volumes after file cleanup completes. Processes virtual/thin VHDX volumes before physical host SSDs so freed blocks propagate cleanly, and automatically skips external USB drives and mechanical hard drives (HDDs).

* **Online NTFS Filesystem Scan:**
  Runs zero-reboot `Repair-Volume -Scan` across internal fixed NTFS volumes. If any volume requires offline or `SpotFix` repair, WinDetox does not interrupt the run; instead it offers a guided repair menu after the summary report.

* **DISM Image Check & Post-Run Repair Menu:**
  Runs native `dism.exe /ScanHealth` and `/CheckHealth /English` (compatible with both x64 and ARM64 in PowerShell 7), auto-deferring cleanly if a Windows Update reboot is pending. If component store corruption is found, defers SFC and offers a post-run repair menu supporting Windows Update online repair, component cleanup + repair, or repair from a local Windows 11 ISO, WIM, ESD, or folder (with an interactive Windows edition index selector).

* **System File Checker (`SFC /scannow`):**
  Runs `sfc.exe /scannow` and analyzes `[SR]` verification and repair entries directly from `C:\Windows\Logs\CBS\CBS.log` rather than relying on ambiguous SFC process exit codes. Monitors live component verification speed and allows pressing `[S]` during verification to skip slow pre-reboot scans cleanly without terminating the script.

* **WSL Platform & Kernel Update (`Advanced`):**
  Checks whether Windows Subsystem for Linux is installed (skipping cleanly in zero seconds if not present) and runs `wsl.exe --update` with UTF-8 output and before/after WSL and Linux kernel version logging.

* **WinSxS Component Store Cleanup (`Advanced`):**
  Runs `dism.exe /Online /Cleanup-Image /AnalyzeComponentStore /English` first (with a live progress heartbeat), logs WinSxS store and backup sizes, and runs `/StartComponentCleanup` only when Windows reports cleanup is recommended.

---

## 6. What WinDetox Intentionally Does Not Do

To stay safe for routine unattended use without breaking logins, app upgrades, personal workflows, or rollback safety nets, WinDetox **never**:

* Deletes web browser passwords, cookies, sessions, history, or caches
* Clears Windows Explorer Recent Files or Taskbar Jump Lists
* Deletes files in your `Downloads` folder
* Wipes `C:\Windows\SoftwareDistribution\DataStore` (your Windows Update history) or `C:\Windows\Installer\$PatchCache$` (which would break future `.msi` / WinGet app upgrades and repairs)
* Deletes protected inbox Windows folders (`IME`, `Help`, `Wallpaper`) that would trigger `DISM` / `SFC` corruption
* Runs `DISM /ResetBase` (which would block uninstalling recent Windows Updates) or purges device driver rollback backups
* Applies undocumented registry "tweaks", telemetry hacks, or OS debloating

---

## 7. Logs & Summary Statuses

At the end of every run, WinDetox prints a summary table to the screen and appends it to `<COMPUTERNAME>_WinDetox_Log_<yyyyMMdd-HHmm>.txt`:

| Status | Meaning |
| :--- | :--- |
| `Success` | Task completed normally with no unresolved issues. |
| `Skipped` | Task did not apply (for example: Windows Updates are paused, Office or WSL is not installed, a service is disabled, or you pressed `[S]` to skip a slow pre-reboot SFC scan). |
| `Warning` | Task completed partially or detected an item that needs attention (such as a pending reboot, a still-pending app upgrade, or component store corruption queued for the post-run repair menu). |
| `Failed` | Task encountered an unexpected error; check the log file for the raw error message. |

During unattended execution, WinDetox temporarily disables Console QuickEdit mode so clicking inside the terminal window cannot accidentally pause the run, and restores your original console mode automatically on exit. It also prevents Windows from entering system sleep while unattended tasks are running (allowing the display to dim normally) and uses a single-instance lock so two WinDetox sessions cannot run concurrently.

---

## 8. License

Released under the [MIT License](LICENSE).
