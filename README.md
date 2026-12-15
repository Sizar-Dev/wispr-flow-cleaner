# Wispr Flow Cleaner

A safe, scan-first Windows utility to inspect and **completely remove every trace of Wispr Flow** after uninstalling the application — including the local SQLite database, voice recording BLOBs, transcripts, active session tokens, installers, browser site data, shortcuts, crash logs, and Windows registry entries.

---

## Why This Tool Exists

Running Wispr Flow's official Squirrel uninstaller (`Update.exe --uninstall`) only removes the main installation folder (`%LOCALAPPDATA%\WisprFlow`), basic shortcuts, and the Windows Uninstall registry key.

It **leaves behind**:
- **`%APPDATA%\Wispr Flow`** — including `flow.sqlite` (which stores local **audio BLOBs** and **transcription history**), daily database snapshots (`backups\`), `session.json` (cached auth tokens), and Chromium/Electron caches. If you reinstall Wispr Flow later, your old local history reappears automatically.
- **Setup executables** left in `%TEMP%` or `Downloads` (often ~350 MB+).
- **Windows traces** — CrashDumps, Windows Error Reporting (`WER`), Prefetch files, Start Menu / Desktop / Recent leftovers, browser storage for `wisprflow.ai`, and numerous Windows Registry entries (protocol handlers, `MuiCache`, `AppCompatFlags`, `RunNotification`, `JumplistData`, `TileProperties`, capability permissions, and per-app audio mixer policies).

**Wispr Flow Cleaner** finds and permanently deletes **all** of these leftovers cleanly — while never touching Windows system-critical files or other applications' data.

---

## Features

- **Read-Only Scan First:** Opens with a compact overview dashboard — nothing is stopped or deleted until you type `YES`.
- **Summary & Detailed Views:** Starts with a clean category table; press `[D]` at any time to toggle the full numbered path-by-path list.
- **Official Uninstaller Integration:** If Wispr Flow is still installed, option `[U]` lets you run its official uninstaller first and automatically re-scans remaining leftovers afterwards.
- **Flexible Cleaning Options:**
  - `[1]` Clean **EVERYTHING** detected (complete wipe of all Wispr Flow files, folders, browser data, and registry traces)
  - `[2]` Clean by **Category** (`APP & DATA`, `SHORTCUTS & TEMP`, `BROWSER DATA`, `REGISTRY & SYSTEM`)
  - `[3]` **Custom Selection** by numbers, ranges, and exclusions (e.g., `1,3,5-8` or `all -18`)
- **Portable Across Any Windows 10/11 PC:** No hardcoded usernames or drive letters; resolves OneDrive/redirected folders, custom `InstallLocation` paths, and 64-bit Windows PowerShell 5.1+ automatically.
- **Safe Process Handling:** Only closes running `Wispr Flow` processes *after* you explicitly confirm deletion with `YES`.
- **Session Logging:** Writes a timestamped log (`WisprFlowCleaner_YYYYMMDD_HHMMSS.log`) next to the script whenever actions or cancellations occur.

---

## Quick Start

1. Download the repository ZIP from [Sizar-Dev/wispr-flow-cleaner](https://github.com/Sizar-Dev/wispr-flow-cleaner) (or clone it with `git clone https://github.com/Sizar-Dev/wispr-flow-cleaner.git`) and keep **`WisprFlowCleaner.bat`** and **`WisprFlowCleaner.ps1`** in the same folder.
2. Double-click **`WisprFlowCleaner.bat`** and accept the UAC Administrator prompt (recommended so `ProgramData`, `Prefetch`, and `HKLM` entries can be scanned; you can also choose `[S]` to scan only your current user profile without Admin).
3. Review the compact overview, press **`[D]`** to inspect every full path if desired, and pick an action.

> **Important:** Deletions performed after typing `YES` are **permanent** (items bypass the Recycle Bin). Always inspect the preview list before confirming.

### CLI Options (PowerShell)

```powershell
# Print compact read-only scan summary and exit
powershell -NoProfile -ExecutionPolicy Bypass -File .\WisprFlowCleaner.ps1 -ScanOnly

# Print full detailed path breakdown and exit
powershell -NoProfile -ExecutionPolicy Bypass -File .\WisprFlowCleaner.ps1 -ScanOnly -Detailed
```

---

## Example Console View

```text
================================================================================
  WISPR FLOW CLEANER
  Scan-first deep removal & trace inspector (read-only until confirmed)
================================================================================
  Scan Time    : 2026-12-14 07:30:00
  User Profile : PC\User  (C:\Users\User)
  Privileges   : Administrator (Full Access)
  App Status   : [!] STILL INSTALLED (v1.6.1818) | 12 process(es) running
  Log File     : C:\...\WisprFlowCleaner_20261214_073000.log
--------------------------------------------------------------------------------

  DETECTED OVERVIEW  (compact summary - press [D] to inspect full paths)
  ------------------------------------------------------------------------------
    Category              Items       Size   Highlights
    --------------------  -----  ---------   --------------------------------------
    [1] APP & DATA            3    1.44 GB   Install dir, Setup exe, AppData DB
    [2] SHORTCUTS & TEMP      3     6.7 KB   Startup, Start Menu, Desktop
    [3] BROWSER DATA          0        0 B   (none found)
    [4] REGISTRY & SYSTEM    12         --   Audio policy, Protocols, AppCompat,...
    --------------------  -----  ---------   --------------------------------------
    TOTAL                    18    1.44 GB   View mode: SUMMARY
```

---

## What It Covers

| Category | Targets |
|---|---|
| **APP & DATA** | `%APPDATA%\Wispr Flow` (`flow.sqlite`, `backups\`, `session.json`, caches), `%LOCALAPPDATA%\WisprFlow`, legacy folders (`Wispr Flow`, `wispr-flow-updater`, marker-verified `Flow`), `Program Files`, `ProgramData`, dynamic `InstallLocation`, and `WisprFlow*.exe` setup installers in `%TEMP%` / `Downloads`. |
| **SHORTCUTS & TEMP** | Start Menu, Startup, CommonStartup, Desktop (including OneDrive redirection & Public Desktop), Taskbar pins, Recent `.lnk` entries, `.wispr*`, `CrashDumps`, `WER` (`ReportArchive` & `ReportQueue`), `%TEMP%`, `%SystemRoot%\Temp`, and `%SystemRoot%\Prefetch`. |
| **BROWSER DATA** | `wisprflow.ai` site storage (`IndexedDB`, `databases`, `File System`, `Storage\ext`, `Service Worker\CacheStorage`) in Chrome, Edge, Brave, Vivaldi, Opera, Opera GX, and Firefox (`storage\default`). |
| **REGISTRY & SYSTEM** | `wispr-flow` protocol/file classes, `App Paths`, `Start\TileProperties`, `Notifications\Settings`, `CapabilityAccessManager\ConsentStore\*\NonPackaged`, `Run` / `RunOnce` / `RunNotification` / `StartupApproved`, `FeatureUsage`, `JumplistData`, `MuiCache`, `AppCompatFlags` (`Compatibility Assistant\Store`, `Layers`, `Apps`), per-app audio policy entries, `Uninstall` keys, and Scheduled Tasks. |

---

## Safety Guardrails (Never Touched)

To protect OS stability and unrelated software, the cleaner explicitly **excludes**:

- `HKLM\SYSTEM\*` (including `Services\bam\State\UserSettings` and kernel-managed state)
- `%LOCALAPPDATA%\SquirrelTemp` (shared staging directory used by other Squirrel/Electron apps such as Discord)
- Windows core directories (`System32`, `SysWOW64`, `WinSxS`, `DriverStore`, `Windows\Installer`)
- Shared Windows notification/input stores (`Notifications\Data`, `wpndatabase.db`, `Spelling\Dictionaries`, `CTF\CUAS`)
- Browser profiles, cookies, history, or storage belonging to any other website
- Broad wildcards in `Documents` or `Downloads`
- The cleaner's own folder, scripts, logs, reports, and `.lnk` shortcuts referencing them

---

## Repository Files

Only the following files belong in the public GitHub repository:

- `WisprFlowCleaner.bat` — UAC elevation & 64-bit PowerShell launcher
- `WisprFlowCleaner.ps1` — Read-only scanner, UI, and removal engine
- `README.md` — Documentation and usage guide
- `LICENSE` — PolyForm Noncommercial License 1.0.0
- `.gitignore` — Prevents local `.log` files and personal notes from being committed

> **Note:** Never upload generated `*.log` files or local machine reports to GitHub, as they contain your local Windows username and file paths.

---

## Note on Cloud Data

Deleting local files does not delete recordings or transcripts already synced to Wispr's servers if cloud sync was enabled. Use your Wispr account settings or contact Wispr support to request server-side data deletion.

---

## License & Attribution

This project is licensed under the **[PolyForm Noncommercial License 1.0.0](LICENSE)** (source-available, non-commercial).

- **Allowed:** You may freely view, use, copy, modify, and share this software for **personal and non-commercial** purposes, provided you keep the license and attribution notice intact.
- **Not Allowed:** **Commercial use, resale, or monetization is strictly prohibited** without prior written permission from the original developer. Any authorized commercial use must always credit the original developer.

```text
Required Notice: Copyright (c) 2026 Sizar-Dev (https://github.com/Sizar-Dev)
```
