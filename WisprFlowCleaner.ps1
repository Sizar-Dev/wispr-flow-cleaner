#Requires -Version 5.1
<#
================================================================================
  Wispr Flow Cleaner
  ------------------------------------------------------------------------------
  SCAN FIRST. Nothing is stopped or deleted until you explicitly confirm.

  Required Notice: Copyright (c) 2026 Sizar-Dev (https://github.com/Sizar-Dev)
  License: PolyForm Noncommercial License 1.0.0 (see LICENSE)

  Usage:  double-click WisprFlowCleaner.bat (requests Admin via UAC).
          Optional CLI flags: -ScanOnly (prints scan and exits),
                              -Detailed (start in full path view).

  PORTABLE BY DESIGN
    - No hard-coded usernames or drive letters.
    - Uses environment variables and [Environment]::GetFolderPath() for
      redirected/OneDrive Desktop, Start Menu, and Startup folders.
    - Runs on 64-bit Windows PowerShell 5.1+ (built into Windows 10/11).
    - Targets the CURRENT Windows user profile + machine-wide Wispr traces.

  SAFETY GUARDRAILS (NEVER TOUCHED)
    - HKLM\SYSTEM\* (including Services\bam, ControlSet*, kernel state)
    - %LOCALAPPDATA%\SquirrelTemp (shared across Squirrel apps like Discord)
    - Windows system directories (System32, SysWOW64, WinSxS, DriverStore)
    - Shared OS notification/input stores (Notifications\Data, Spelling, CTF)
    - Unrelated browser profiles, cookies, or other websites' data
    - This tool's own folder, scripts, logs, reports, and shortcuts to them
================================================================================
#>
param(
    [switch]$ScanOnly,
    [switch]$Detailed
)

$ErrorActionPreference = 'SilentlyContinue'

try {
    [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
} catch { }

$script:Root = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $script:Root) { $script:Root = (Get-Location).Path }
$script:Log  = Join-Path $script:Root ('WisprFlowCleaner_{0:yyyyMMdd_HHmmss}.log' -f (Get-Date))

$script:GroupOrder = @('APP', 'TEMP', 'BROWSER', 'REGISTRY')
$script:GroupTitles = @{
    'APP'      = 'APP & DATA'
    'TEMP'     = 'SHORTCUTS & TEMP'
    'BROWSER'  = 'BROWSER DATA'
    'REGISTRY' = 'REGISTRY & SYSTEM'
}

$script:WshShell = $null

# =============================================================================
#  HELPERS
# =============================================================================

function Test-Admin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $pr = New-Object Security.Principal.WindowsPrincipal($id)
        return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Write-Log {
    param([string]$Message)
    try {
        Add-Content -LiteralPath $script:Log -Value ('[{0:HH:mm:ss}] {1}' -f (Get-Date), $Message) -Encoding UTF8
    } catch { }
}

function Format-Size {
    param([double]$Bytes)
    if ($Bytes -lt 0) { return ('-' + (Format-Size (-$Bytes))) }
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N2} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N1} KB' -f ($Bytes / 1KB)) }
    return ('{0} B' -f [int64][Math]::Round($Bytes))
}

function Get-NormalizedFullPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    try {
        return ([System.IO.Path]::GetFullPath($Path)).TrimEnd('\')
    } catch {
        return $Path.TrimEnd('\')
    }
}

function Test-PathUnderRoot {
    param([string]$CandidatePath, [string]$RootPath)
    $normCand = Get-NormalizedFullPath $CandidatePath
    $normRoot = Get-NormalizedFullPath $RootPath
    if (-not $normCand -or -not $normRoot) { return $false }
    if ($normCand.Equals($normRoot, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    return $normCand.StartsWith(($normRoot + '\'), [StringComparison]::OrdinalIgnoreCase)
}

function Get-ShortcutTarget {
    param([string]$LnkPath)
    if (-not $LnkPath -or $LnkPath -notmatch '(?i)\.lnk$') { return '' }
    try {
        if (-not $script:WshShell) {
            $script:WshShell = New-Object -ComObject WScript.Shell
        }
        $sc = $script:WshShell.CreateShortcut($LnkPath)
        return [string]$sc.TargetPath
    } catch {
        return ''
    }
}

function Test-IsOwnToolArtifact {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    if (Test-PathUnderRoot -CandidatePath $Path -RootPath $script:Root) { return $true }

    $leaf = [System.IO.Path]::GetFileName($Path)
    if ($leaf -match '(?i)^(WisprFlowClean(er|up)|wispr-flow-clean(er|up))([\._-].*)?$') { return $true }

    if ($leaf -match '(?i)\.lnk$') {
        $target = Get-ShortcutTarget -LnkPath $Path
        if ($target) {
            if (Test-PathUnderRoot -CandidatePath $target -RootPath $script:Root) { return $true }
            $targetLeaf = [System.IO.Path]::GetFileName($target)
            if ($targetLeaf -match '(?i)^(WisprFlowClean(er|up)|wispr-flow-clean(er|up))([\._-].*)?$') { return $true }
        }
    }
    return $false
}

function Get-DirStats {
    param([string]$Path)
    $bytes = [double]0
    $files = 0
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
        return [pscustomobject]@{ Bytes = $bytes; Files = $files }
    }

    $stack = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
    try {
        $rootInfo = New-Object System.IO.DirectoryInfo($Path)
        if (($rootInfo.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
            $stack.Push($rootInfo)
        }
    } catch {
        return [pscustomobject]@{ Bytes = $bytes; Files = $files }
    }

    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        try {
            foreach ($f in $dir.GetFiles()) {
                $bytes += [double]$f.Length
                $files++
            }
        } catch { }
        try {
            foreach ($sub in $dir.GetDirectories()) {
                if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
                    $stack.Push($sub)
                }
            }
        } catch { }
    }
    return [pscustomobject]@{ Bytes = $bytes; Files = $files }
}

function Get-FlowProcesses {
    return @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $_.ProcessName -match '(?i)wispr' -or
        ($_.Path -and $_.Path -match '(?i)[\\/](WisprFlow|Wispr\s+Flow)[\\/]')
    })
}

function Stop-FlowProcessesSafely {
    $procs = Get-FlowProcesses
    if ($procs.Count -eq 0) { return [pscustomobject]@{ Stopped = $true; Remaining = 0 } }

    $procs | Stop-Process -Force -ErrorAction SilentlyContinue
    for ($i = 0; $i -lt 10; $i++) {
        Start-Sleep -Milliseconds 300
        $left = Get-FlowProcesses
        if ($left.Count -eq 0) {
            Write-Log 'Stopped running Wispr Flow process(es)'
            return [pscustomobject]@{ Stopped = $true; Remaining = 0 }
        }
    }

    $finalLeft = Get-FlowProcesses
    Write-Log ('WARNING: {0} Wispr Flow process(es) still running after Stop-Process' -f $finalLeft.Count)
    return [pscustomobject]@{ Stopped = ($finalLeft.Count -eq 0); Remaining = $finalLeft.Count }
}

function Get-TotalFreeSpace {
    $total = [double]0
    try {
        foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
            if ($d.IsReady -and $d.DriveType -eq [System.IO.DriveType]::Fixed) {
                $total += [double]$d.AvailableFreeSpace
            }
        }
    } catch { }
    return $total
}

function Test-WisprDirMarker {
    param([string]$Path)
    $named = Get-ChildItem -LiteralPath $Path -Recurse -Depth 2 -Force -ErrorAction SilentlyContinue |
             Where-Object { $_.Name -match '(?i)wispr' } | Select-Object -First 1
    if ($named) { return $true }

    foreach ($db in @('flow.sqlite', 'flow.db', 'history.db', 'wispr.db', 'flow.sqlite3')) {
        if (Test-Path -LiteralPath (Join-Path $Path $db)) { return $true }
    }

    foreach ($cf in @('config.json', 'session.json', 'settings.json', 'preferences.json')) {
        $fp = Join-Path $Path $cf
        if (Test-Path -LiteralPath $fp) {
            $txt = Get-Content -LiteralPath $fp -Raw -ErrorAction SilentlyContinue
            if ($txt -match '(?i)wispr|flow\.sqlite') { return $true }
        }
    }
    return $false
}

function Add-UniquePath {
    param([System.Collections.Generic.List[string]]$List, [string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    $norm = Get-NormalizedFullPath $Path
    if (-not $norm) { return }
    foreach ($existing in $List) {
        if ($existing.Equals($norm, [StringComparison]::OrdinalIgnoreCase)) { return }
    }
    $List.Add($norm)
}

function Split-CommandLine {
    param([string]$Cmd)
    if ([string]::IsNullOrWhiteSpace($Cmd)) { return $null }
    $trimmed = $Cmd.Trim()
    if ($trimmed.StartsWith('"')) {
        $endQuote = $trimmed.IndexOf('"', 1)
        if ($endQuote -gt 1) {
            $exe = $trimmed.Substring(1, $endQuote - 1)
            $args = $trimmed.Substring($endQuote + 1).Trim()
            return [pscustomobject]@{ FilePath = $exe; Arguments = $args }
        }
    }
    if ($trimmed -match '^([^\s]+\.exe)\s*(.*)$') {
        return [pscustomobject]@{ FilePath = $Matches[1]; Arguments = $Matches[2].Trim() }
    }
    return $null
}

# =============================================================================
#  ITEM FACTORY & APP STATUS
# =============================================================================

function New-CleanItem {
    param(
        [string]$Group,
        [string]$Desc,
        [string]$Kind,
        [string]$OpsPath,
        [string]$Display,
        [double]$Bytes = 0,
        [int]$Files = 0,
        [string]$ValueName = '',
        [string[]]$List = @(),
        [bool]$IsUninstallEntry = $false
    )
    return [pscustomobject]@{
        Group            = $Group
        Desc             = $Desc
        Kind             = $Kind
        OpsPath          = $OpsPath
        Display          = $Display
        Bytes            = $Bytes
        Files            = $Files
        ValueName        = $ValueName
        List             = @($List)
        IsUninstallEntry = $IsUninstallEntry
    }
}

function Get-InstalledAppStatus {
    $uninstallRoots = @(
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKCU:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
    )

    $isInstalled = $false
    $version = ''
    $uninstallCmd = ''
    $quietUninstallCmd = ''
    $installLocations = New-Object System.Collections.Generic.List[string]

    foreach ($root in $uninstallRoots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        foreach ($child in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
            $p = Get-ItemProperty -LiteralPath $child.PSPath -ErrorAction SilentlyContinue
            if (-not $p) { continue }
            $hit = ($child.PSChildName -match '(?i)wispr') -or
                   ($p.DisplayName -match '(?i)wispr') -or
                   ($p.InstallLocation -match '(?i)wispr') -or
                   ($p.DisplayIcon -match '(?i)wispr')
            if (-not $hit) { continue }

            if ($p.DisplayVersion -and -not $version) { $version = [string]$p.DisplayVersion }

            if ($p.InstallLocation) {
                $loc = Get-NormalizedFullPath ([string]$p.InstallLocation)
                $leaf = [System.IO.Path]::GetFileName($loc)
                if ($loc -and ($leaf -match '(?i)wispr') -and (Test-Path -LiteralPath $loc -PathType Container)) {
                    Add-UniquePath -List $installLocations -Path $loc
                }
            }

            if ($p.QuietUninstallString -and -not $quietUninstallCmd) {
                $parsed = Split-CommandLine ([string]$p.QuietUninstallString)
                if ($parsed -and (Test-Path -LiteralPath $parsed.FilePath -PathType Leaf)) {
                    $quietUninstallCmd = [string]$p.QuietUninstallString
                    $isInstalled = $true
                }
            }
            if ($p.UninstallString -and -not $uninstallCmd) {
                $parsed = Split-CommandLine ([string]$p.UninstallString)
                if ($parsed -and (Test-Path -LiteralPath $parsed.FilePath -PathType Leaf)) {
                    $uninstallCmd = [string]$p.UninstallString
                    $isInstalled = $true
                }
            }
        }
    }

    # Also check common executable locations even if Uninstall entry was already removed
    $exeCandidates = @(
        (Join-Path $env:LOCALAPPDATA 'WisprFlow\Wispr Flow.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\Wispr Flow\Wispr Flow.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\wispr-flow\Wispr Flow.exe')
    )
    if ($env:ProgramFiles) { $exeCandidates += (Join-Path $env:ProgramFiles 'Wispr Flow\Wispr Flow.exe') }
    if (${env:ProgramFiles(x86)}) { $exeCandidates += (Join-Path ${env:ProgramFiles(x86)} 'Wispr Flow\Wispr Flow.exe') }
    foreach ($exe in $exeCandidates) {
        if (Test-Path -LiteralPath $exe -PathType Leaf) {
            $isInstalled = $true
            if (-not $version) {
                try { $version = (Get-Item -LiteralPath $exe -Force).VersionInfo.ProductVersion } catch { }
            }
            break
        }
    }

    $procs = Get-FlowProcesses
    if ($procs.Count -gt 0) { $isInstalled = $true }

    return [pscustomobject]@{
        IsInstalled       = $isInstalled
        Version           = $version
        UninstallCmd      = $uninstallCmd
        QuietUninstallCmd = $quietUninstallCmd
        InstallLocations  = @($installLocations)
        ProcessCount      = $procs.Count
    }
}

# =============================================================================
#  DECLARATIVE & TARGETED SCAN DEFINITIONS
# =============================================================================

function Get-TargetDefinitions {
    param($AppStatus)

    $L = New-Object System.Collections.Generic.List[object]

    # ---- APP: Main data, install folders & installers ----
    $L.Add([pscustomobject]@{ Group='APP'; Kind='Dir'; Path=(Join-Path $env:APPDATA      'Wispr Flow');         Desc='Main data folder (SQLite DB, audio BLOBs, session, caches, backups)' })
    $L.Add([pscustomobject]@{ Group='APP'; Kind='Dir'; Path=(Join-Path $env:LOCALAPPDATA 'WisprFlow');           Desc='Install directory + Squirrel packages' })
    $L.Add([pscustomobject]@{ Group='APP'; Kind='Dir'; Path=(Join-Path $env:LOCALAPPDATA 'Wispr Flow');          Desc='Legacy local cache folder' })
    $L.Add([pscustomobject]@{ Group='APP'; Kind='Dir'; Path=(Join-Path $env:LOCALAPPDATA 'wispr-flow-updater');  Desc='Legacy updater folder' })
    $L.Add([pscustomobject]@{ Group='APP'; Kind='Dir'; Path=(Join-Path $env:LOCALAPPDATA 'Programs\Wispr Flow'); Desc='Per-user install folder (Programs)' })
    $L.Add([pscustomobject]@{ Group='APP'; Kind='Dir'; Path=(Join-Path $env:LOCALAPPDATA 'Programs\wispr-flow'); Desc='Per-user install folder (Programs)' })
    $L.Add([pscustomobject]@{ Group='APP'; Kind='Dir'; Path=(Join-Path $env:APPDATA      'Flow');                Desc='Legacy pre-rename data folder'; RequireMarker=$true })

    if ($env:ProgramFiles) {
        $L.Add([pscustomobject]@{ Group='APP'; Kind='Dir'; Path=(Join-Path $env:ProgramFiles 'Wispr Flow'); Desc='Machine-wide install folder (Program Files)' })
    }
    if (${env:ProgramFiles(x86)}) {
        $L.Add([pscustomobject]@{ Group='APP'; Kind='Dir'; Path=(Join-Path ${env:ProgramFiles(x86)} 'Wispr Flow'); Desc='Machine-wide install folder (Program Files x86)' })
    }
    if ($env:ProgramData) {
        $L.Add([pscustomobject]@{ Group='APP'; Kind='Dir'; Path=(Join-Path $env:ProgramData 'Wispr Flow'); Desc='Machine-wide data folder (ProgramData)' })
        $L.Add([pscustomobject]@{ Group='APP'; Kind='Dir'; Path=(Join-Path $env:ProgramData 'WisprFlow');  Desc='Machine-wide data folder (ProgramData)' })
    }

    # Dynamic InstallLocation from Uninstall registry entry (handles custom drives)
    if ($AppStatus -and $AppStatus.InstallLocations) {
        foreach ($loc in $AppStatus.InstallLocations) {
            $L.Add([pscustomobject]@{ Group='APP'; Kind='Dir'; Path=$loc; Desc='Install folder reported by Windows Uninstall entry' })
        }
    }

    # Explicit installer executables in Downloads (strict pattern, never generic *wispr*)
    $downloads = New-Object System.Collections.Generic.List[string]
    if ($env:USERPROFILE) { Add-UniquePath $downloads (Join-Path $env:USERPROFILE 'Downloads') }
    try {
        $shellDl = (New-Object -ComObject Shell.Application).NameSpace('shell:Downloads').Self.Path
        if ($shellDl) { Add-UniquePath $downloads $shellDl }
    } catch { }
    foreach ($dl in $downloads) {
        $L.Add([pscustomobject]@{ Group='APP'; Kind='InstallerGlob'; Parent=$dl; Pattern='WisprFlow*.exe'; Depth=0; Desc='Downloaded Wispr Flow installer executable' })
    }

    # ---- TEMP: Shortcuts, CrashDumps, WER, Temp, Prefetch ----
    $programsDirs = New-Object System.Collections.Generic.List[string]
    Add-UniquePath $programsDirs (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs')
    Add-UniquePath $programsDirs ([Environment]::GetFolderPath('Programs'))
    foreach ($p in $programsDirs) {
        $L.Add([pscustomobject]@{ Group='TEMP'; Kind='DirGlob'; Parent=$p; Pattern='*Wispr*'; Depth=0; Desc='Start Menu shortcut or folder' })
    }

    $startMenuRoots = New-Object System.Collections.Generic.List[string]
    Add-UniquePath $startMenuRoots (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu')
    Add-UniquePath $startMenuRoots ([Environment]::GetFolderPath('StartMenu'))
    foreach ($sm in $startMenuRoots) {
        $L.Add([pscustomobject]@{ Group='TEMP'; Kind='DirGlob'; Parent=$sm; Pattern='*Wispr*.lnk'; Depth=0; Desc='Start Menu root shortcut' })
    }

    $startupDirs = New-Object System.Collections.Generic.List[string]
    Add-UniquePath $startupDirs (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup')
    Add-UniquePath $startupDirs ([Environment]::GetFolderPath('Startup'))
    foreach ($su in $startupDirs) {
        $L.Add([pscustomobject]@{ Group='TEMP'; Kind='DirGlob'; Parent=$su; Pattern='*Wispr*.lnk'; Depth=0; Desc='Auto-launch Startup shortcut' })
    }

    $commonPrograms = New-Object System.Collections.Generic.List[string]
    if ($env:ProgramData) { Add-UniquePath $commonPrograms (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs') }
    Add-UniquePath $commonPrograms ([Environment]::GetFolderPath('CommonPrograms'))
    foreach ($cp in $commonPrograms) {
        $L.Add([pscustomobject]@{ Group='TEMP'; Kind='DirGlob'; Parent=$cp; Pattern='*Wispr*'; Depth=0; Desc='All-users Start Menu entry' })
    }

    $commonStartup = New-Object System.Collections.Generic.List[string]
    if ($env:ProgramData) { Add-UniquePath $commonStartup (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\Startup') }
    Add-UniquePath $commonStartup ([Environment]::GetFolderPath('CommonStartup'))
    foreach ($cs in $commonStartup) {
        $L.Add([pscustomobject]@{ Group='TEMP'; Kind='DirGlob'; Parent=$cs; Pattern='*Wispr*.lnk'; Depth=0; Desc='All-users Startup shortcut' })
    }

    $desktops = New-Object System.Collections.Generic.List[string]
    if ($env:USERPROFILE) { Add-UniquePath $desktops (Join-Path $env:USERPROFILE 'Desktop') }
    Add-UniquePath $desktops ([Environment]::GetFolderPath('Desktop'))
    if ($env:PUBLIC) { Add-UniquePath $desktops (Join-Path $env:PUBLIC 'Desktop') }
    Add-UniquePath $desktops ([Environment]::GetFolderPath('CommonDesktopDirectory'))
    foreach ($d in $desktops) {
        $L.Add([pscustomobject]@{ Group='TEMP'; Kind='DirGlob'; Parent=$d; Pattern='*Wispr*.lnk'; Depth=0; Desc='Desktop shortcut' })
    }

    $taskbar = Join-Path $env:APPDATA 'Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar'
    $L.Add([pscustomobject]@{ Group='TEMP'; Kind='DirGlob'; Parent=$taskbar; Pattern='*Wispr*.lnk'; Depth=0; Desc='Taskbar pinned shortcut' })
    $L.Add([pscustomobject]@{ Group='TEMP'; Kind='DirGlob'; Parent=(Join-Path $env:APPDATA 'Microsoft\Windows\Recent'); Pattern='*Wispr*'; Depth=0; Desc='Windows Recent items shortcut' })

    if ($env:USERPROFILE) {
        $L.Add([pscustomobject]@{ Group='TEMP'; Kind='DirGlob'; Parent=$env:USERPROFILE; Pattern='.wispr*'; Depth=0; Desc='Hidden .wispr config/cache folder' })
    }

    $L.Add([pscustomobject]@{ Group='TEMP'; Kind='DirGlob'; Parent=(Join-Path $env:LOCALAPPDATA 'CrashDumps'); Pattern='Wispr*'; Depth=0; Desc='Windows crash dump file' })
    $L.Add([pscustomobject]@{ Group='TEMP'; Kind='DirGlob'; Parent=(Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\WER\ReportArchive'); Pattern='*Wispr*'; Depth=0; Desc='Windows Error Reporting archive (local)' })
    $L.Add([pscustomobject]@{ Group='TEMP'; Kind='DirGlob'; Parent=(Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\WER\ReportQueue');   Pattern='*Wispr*'; Depth=0; Desc='Windows Error Reporting queue (local)' })
    if ($env:ProgramData) {
        $L.Add([pscustomobject]@{ Group='TEMP'; Kind='DirGlob'; Parent=(Join-Path $env:ProgramData 'Microsoft\Windows\WER\ReportArchive'); Pattern='*Wispr*'; Depth=0; Desc='Windows Error Reporting archive (all users)' })
        $L.Add([pscustomobject]@{ Group='TEMP'; Kind='DirGlob'; Parent=(Join-Path $env:ProgramData 'Microsoft\Windows\WER\ReportQueue');   Pattern='*Wispr*'; Depth=0; Desc='Windows Error Reporting queue (all users)' })
    }

    if ($env:TEMP) {
        $L.Add([pscustomobject]@{ Group='TEMP'; Kind='DirGlob'; Parent=$env:TEMP; Pattern='*wispr*'; Depth=2; Desc='User temporary leftover' })
    }
    if ($env:SystemRoot) {
        $L.Add([pscustomobject]@{ Group='TEMP'; Kind='DirGlob'; Parent=(Join-Path $env:SystemRoot 'Temp');     Pattern='*wispr*'; Depth=2; Desc='Windows Temp leftover' })
        $L.Add([pscustomobject]@{ Group='TEMP'; Kind='DirGlob'; Parent=(Join-Path $env:SystemRoot 'Prefetch'); Pattern='*WISPR*'; Depth=0; Desc='Windows Prefetch cache' })
    }

    # ---- REGISTRY: Keys & Values ----
    foreach ($root in @('HKCU:\Software\Classes', 'HKLM:\Software\Classes')) {
        $L.Add([pscustomobject]@{ Group='REGISTRY'; Kind='RegKeyGlob'; Parent=$root; Pattern='*wispr*'; Desc=('URL protocol / file association ({0})' -f $root) })
    }
    $L.Add([pscustomobject]@{ Group='REGISTRY'; Kind='RegKeyGlob'; Parent='HKCU:\Software\Microsoft\Windows\CurrentVersion\App Paths'; Pattern='*Wispr*'; Desc='Per-user App Paths entry' })
    $L.Add([pscustomobject]@{ Group='REGISTRY'; Kind='RegKeyGlob'; Parent='HKLM:\Software\Microsoft\Windows\CurrentVersion\App Paths'; Pattern='*Wispr*'; Desc='Machine App Paths entry' })
    $L.Add([pscustomobject]@{ Group='REGISTRY'; Kind='RegKeyGlob'; Parent='HKCU:\Software\Microsoft\Windows\CurrentVersion\Start\TileProperties'; Pattern='*Wispr*'; Desc='Start-menu tile properties' })
    $L.Add([pscustomobject]@{ Group='REGISTRY'; Kind='RegKeyGlob'; Parent='HKCU:\Software\Microsoft\Windows\CurrentVersion\Notifications\Settings'; Pattern='*Wispr*'; Desc='Windows notification settings' })

    foreach ($root in @('HKCU:\Software', 'HKLM:\Software', 'HKLM:\Software\WOW6432Node')) {
        $L.Add([pscustomobject]@{ Group='REGISTRY'; Kind='RegKeyGlob'; Parent=$root; Pattern='*Wispr*'; Desc=('Leftover Software key ({0})' -f $root) })
    }

    foreach ($kv in @(
        @{ Key='HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'; Desc='Current user Run autostart value' },
        @{ Key='HKLM:\Software\Microsoft\Windows\CurrentVersion\Run'; Desc='Machine Run autostart value' },
        @{ Key='HKCU:\Software\Microsoft\Windows\CurrentVersion\RunOnce'; Desc='Current user RunOnce value' },
        @{ Key='HKLM:\Software\Microsoft\Windows\CurrentVersion\RunOnce'; Desc='Machine RunOnce value' },
        @{ Key='HKCU:\Software\Microsoft\Windows\CurrentVersion\RunNotification'; Desc='Startup notification state' },
        @{ Key='HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\StartupFolder'; Desc='Startup folder approval state' },
        @{ Key='HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run'; Desc='Run key startup approval state' },
        @{ Key='HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\FeatureUsage\AppSwitched'; Desc='Windows FeatureUsage (AppSwitched)' },
        @{ Key='HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\FeatureUsage\AppLaunch'; Desc='Windows FeatureUsage (AppLaunch)' },
        @{ Key='HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\FeatureUsage\ShowJumpView'; Desc='Windows FeatureUsage (ShowJumpView)' },
        @{ Key='HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\FeatureUsage\AppBadgeUpdated'; Desc='Windows FeatureUsage (AppBadgeUpdated)' },
        @{ Key='HKCU:\Software\Microsoft\Windows\CurrentVersion\ApplicationAssociationToasts'; Desc='Protocol association toast record' },
        @{ Key='HKCU:\Software\Microsoft\Windows\CurrentVersion\Search\JumplistData'; Desc='Windows Search jumplist history' },
        @{ Key='HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\Shell\MuiCache'; Desc='Windows Shell MUI app name cache' },
        @{ Key='HKCU:\Software\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Compatibility Assistant\Store'; Desc='Program Compatibility Assistant execution store' },
        @{ Key='HKCU:\Software\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Layers'; Desc='Per-user compatibility layers' },
        @{ Key='HKLM:\Software\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Apps'; Desc='Machine AppCompatFlags entry' },
        @{ Key='HKLM:\Software\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Apps\Remaining'; Desc='Machine AppCompatFlags remaining entry' }
    )) {
        $L.Add([pscustomobject]@{ Group='REGISTRY'; Kind='RegValueScan'; Key=$kv.Key; Desc=$kv.Desc })
    }

    $L.Add([pscustomobject]@{
        Group='REGISTRY'; Kind='RegKeyValueDataGlob'
        Parent='HKCU:\Software\Microsoft\Internet Explorer\LowRegistry\Audio\PolicyConfig\PropertyStore'
        Desc='Per-app audio mixer policy records referencing Wispr Flow'
    })

    return $L
}

# =============================================================================
#  SPECIALIZED SCANNERS (Browsers, ConsentStore, Uninstall, Tasks)
# =============================================================================

function Add-BrowserHit {
    param(
        [System.Collections.Generic.List[object]]$List,
        [System.IO.FileSystemInfo]$Hit,
        [string]$BrowserName
    )
    $desc = '{0} site storage (wisprflow.ai)' -f $BrowserName
    if ($Hit.PSIsContainer) {
        $s = Get-DirStats $Hit.FullName
        $List.Add((New-CleanItem -Group 'BROWSER' -Desc $desc -Kind 'BrowserDir' -OpsPath $Hit.FullName -Display $Hit.FullName -Bytes $s.Bytes -Files $s.Files))
    } else {
        $List.Add((New-CleanItem -Group 'BROWSER' -Desc $desc -Kind 'BrowserFile' -OpsPath $Hit.FullName -Display $Hit.FullName -Bytes ([double]$Hit.Length) -Files 1))
    }
}

function Get-BrowserMatches {
    $out = New-Object System.Collections.Generic.List[object]

    $chromium = @(
        @{ Name='Chrome';   Path=(Join-Path $env:LOCALAPPDATA 'Google\Chrome\User Data') },
        @{ Name='Edge';     Path=(Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\User Data') },
        @{ Name='Brave';    Path=(Join-Path $env:LOCALAPPDATA 'BraveSoftware\Brave-Browser\User Data') },
        @{ Name='Vivaldi';  Path=(Join-Path $env:LOCALAPPDATA 'Vivaldi\User Data') },
        @{ Name='Opera';    Path=(Join-Path $env:APPDATA      'Opera Software\Opera Stable') },
        @{ Name='Opera GX'; Path=(Join-Path $env:APPDATA      'Opera Software\Opera GX Stable') }
    )

    $skipDirs = @('ShaderCache', 'GrShaderCache', 'GraphiteDawnCache', 'Crashpad', 'BrowserMetrics', 'WidevineCdm', 'ZxcvbnData', 'MEIPreload', 'Crowd Deny', 'Subresource Filter', 'SafetyTips')
    $storageTargets = @(
        @{ Sub='IndexedDB';                    Depth=0 },
        @{ Sub='databases';                    Depth=0 },
        @{ Sub='File System';                  Depth=1 },
        @{ Sub='Storage\ext';                  Depth=1 },
        @{ Sub='Service Worker\CacheStorage';  Depth=1 }
    )

    foreach ($b in $chromium) {
        if (-not $b.Path -or -not (Test-Path -LiteralPath $b.Path -PathType Container)) { continue }

        $profileRoots = New-Object System.Collections.Generic.List[string]
        $profileRoots.Add($b.Path)
        foreach ($sub in @(Get-ChildItem -LiteralPath $b.Path -Directory -Force -ErrorAction SilentlyContinue)) {
            if ($skipDirs -contains $sub.Name) { continue }
            $profileRoots.Add($sub.FullName)
        }

        foreach ($prof in $profileRoots) {
            foreach ($st in $storageTargets) {
                $stPath = Join-Path $prof $st.Sub
                if (-not (Test-Path -LiteralPath $stPath -PathType Container)) { continue }
                $gci = @{ LiteralPath=$stPath; Filter='*wisprflow.ai*'; Force=$true; ErrorAction='SilentlyContinue' }
                if ($st.Depth -gt 0) { $gci['Recurse'] = $true; $gci['Depth'] = $st.Depth }
                foreach ($hit in @(Get-ChildItem @gci)) {
                    Add-BrowserHit -List $out -Hit $hit -BrowserName $b.Name
                }
            }
        }
    }

    # Firefox stores origin data in <profile>\storage\default\https+++*wisprflow.ai*
    foreach ($ffRoot in @(
        (Join-Path $env:APPDATA      'Mozilla\Firefox\Profiles'),
        (Join-Path $env:LOCALAPPDATA 'Mozilla\Firefox\Profiles')
    )) {
        if (-not (Test-Path -LiteralPath $ffRoot -PathType Container)) { continue }
        foreach ($prof in @(Get-ChildItem -LiteralPath $ffRoot -Directory -Force -ErrorAction SilentlyContinue)) {
            $storageDefault = Join-Path $prof.FullName 'storage\default'
            if (-not (Test-Path -LiteralPath $storageDefault -PathType Container)) { continue }
            foreach ($hit in @(Get-ChildItem -LiteralPath $storageDefault -Filter 'https+++*wisprflow.ai*' -Force -ErrorAction SilentlyContinue)) {
                Add-BrowserHit -List $out -Hit $hit -BrowserName 'Firefox'
            }
        }
    }

    return $out
}

function Get-ConsentStoreMatches {
    $out = New-Object System.Collections.Generic.List[object]
    $base = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore'
    if (-not (Test-Path -LiteralPath $base)) { return $out }

    foreach ($cap in @(Get-ChildItem -LiteralPath $base -ErrorAction SilentlyContinue)) {
        $nonPkg = Join-Path $cap.PSPath 'NonPackaged'
        if (-not (Test-Path -LiteralPath $nonPkg)) { continue }
        foreach ($c in @(Get-ChildItem -LiteralPath $nonPkg -ErrorAction SilentlyContinue)) {
            if ($c.PSChildName -like '*Wispr*') {
                $out.Add((New-CleanItem -Group 'REGISTRY' `
                    -Desc ('Capability permission record ({0})' -f $cap.PSChildName) `
                    -Kind 'RegKey' -OpsPath $c.PSPath -Display $c.Name))
            }
        }
    }
    return $out
}

function Get-UninstallMatches {
    param([bool]$AppIsInstalled)
    $out = New-Object System.Collections.Generic.List[object]
    $roots = @(
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKCU:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall',
        'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
    )
    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        foreach ($child in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
            $p = Get-ItemProperty -LiteralPath $child.PSPath -ErrorAction SilentlyContinue
            if (-not $p) { continue }
            $hit = ($child.PSChildName -match '(?i)wispr') -or
                   ($p.DisplayName -match '(?i)wispr') -or
                   ($p.InstallLocation -match '(?i)wispr') -or
                   ($p.DisplayIcon -match '(?i)wispr')
            if ($hit) {
                $name = if ($p.DisplayName) { [string]$p.DisplayName } else { $child.PSChildName }
                $desc = "Windows Uninstall entry: $name"
                if ($AppIsInstalled) {
                    $desc += ' [!] Keep while app is still installed'
                }
                $out.Add((New-CleanItem -Group 'REGISTRY' -Desc $desc -Kind 'RegKey' -OpsPath $child.PSPath -Display $child.Name -IsUninstallEntry $true))
            }
        }
    }
    return $out
}

function Get-RegValueMatches {
    param([string]$Key, [string]$Desc)
    $out = New-Object System.Collections.Generic.List[object]
    if (-not (Test-Path -LiteralPath $Key)) { return $out }
    $props = Get-ItemProperty -LiteralPath $Key -ErrorAction SilentlyContinue
    if (-not $props) { return $out }

    foreach ($pp in $props.PSObject.Properties) {
        if ($pp.Name -match '^(PSPath|PSParentPath|PSChildName|PSDrive|PSProvider)$') { continue }
        $isHit = ($pp.Name -match '(?i)wispr')
        if (-not $isHit -and $pp.Value -is [string] -and $pp.Value -match '(?i)wispr') { $isHit = $true }
        if (-not $isHit -and $pp.Value -is [string[]]) {
            foreach ($s in $pp.Value) {
                if ($s -match '(?i)wispr') { $isHit = $true; break }
            }
        }
        if ($isHit) {
            $dispKey = $Key -replace '^HKCU:', 'HKEY_CURRENT_USER' -replace '^HKLM:', 'HKEY_LOCAL_MACHINE'
            $disp = ('{0} -> {1}' -f $dispKey, $pp.Name)
            $out.Add((New-CleanItem -Group 'REGISTRY' -Desc $Desc -Kind 'RegValue' -OpsPath $Key -Display $disp -ValueName $pp.Name))
        }
    }
    return $out
}

function Get-ScheduledTaskMatches {
    $out = New-Object System.Collections.Generic.List[object]
    if (-not (Get-Command Get-ScheduledTask -ErrorAction SilentlyContinue)) { return $out }
    foreach ($t in @(Get-ScheduledTask -ErrorAction SilentlyContinue)) {
        $exec = ''
        try { $exec = ($t.Actions | ForEach-Object { $_.Execute }) -join ' ' } catch { }
        if ($t.TaskName -match '(?i)wispr' -or $t.TaskPath -match '(?i)wispr' -or $exec -match '(?i)wispr') {
            $out.Add((New-CleanItem -Group 'REGISTRY' `
                -Desc 'Windows Scheduled Task' -Kind 'Task' `
                -OpsPath $t.TaskPath -Display ($t.TaskPath + $t.TaskName) `
                -ValueName $t.TaskName))
        }
    }
    return $out
}

# =============================================================================
#  SCAN ENGINE (READ-ONLY)
# =============================================================================

function Invoke-Scan {
    param($AppStatus)

    if (-not $AppStatus) { $AppStatus = Get-InstalledAppStatus }

    $found = New-Object System.Collections.Generic.List[object]
    $seen  = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)

    function Add-Unique($item) {
        if (-not $item) { return }
        if ($item.Kind -in @('Dir', 'File', 'Installer', 'BrowserDir', 'BrowserFile')) {
            if (Test-IsOwnToolArtifact -Path $item.OpsPath) { return }
        }
        $key = '{0}|{1}' -f $item.Kind, $item.OpsPath
        if ($item.Kind -eq 'RegValue') { $key = '{0}|{1}|{2}' -f $item.Kind, $item.OpsPath, $item.ValueName }
        if ($item.Kind -eq 'Task') { $key = '{0}|{1}|{2}' -f $item.Kind, $item.OpsPath, $item.ValueName }
        if ($seen.Add($key)) { $found.Add($item) }
    }

    foreach ($t in (Get-TargetDefinitions -AppStatus $AppStatus)) {
        switch ($t.Kind) {

            'Dir' {
                if (Test-Path -LiteralPath $t.Path -PathType Container) {
                    if (Test-IsOwnToolArtifact -Path $t.Path) { continue }
                    $ok = $true
                    if ($t.RequireMarker -eq $true) {
                        $ok = Test-WisprDirMarker $t.Path
                        if (-not $ok) { Write-Log ('SKIPPED ambiguous folder (no Wispr marker): {0}' -f $t.Path) }
                    }
                    if ($ok) {
                        $s = Get-DirStats $t.Path
                        Add-Unique (New-CleanItem -Group $t.Group -Desc $t.Desc -Kind 'Dir' -OpsPath $t.Path -Display $t.Path -Bytes $s.Bytes -Files $s.Files)
                    }
                }
            }

            'InstallerGlob' {
                if (Test-Path -LiteralPath $t.Parent -PathType Container) {
                    foreach ($h in @(Get-ChildItem -LiteralPath $t.Parent -Filter $t.Pattern -File -Force -ErrorAction SilentlyContinue)) {
                        if ($h.Name -match '(?i)^WisprFlow(Setup|Installer).*\.exe$') {
                            Add-Unique (New-CleanItem -Group $t.Group -Desc $t.Desc -Kind 'Installer' -OpsPath $h.FullName -Display $h.FullName -Bytes ([double]$h.Length) -Files 1)
                        }
                    }
                }
            }

            'DirGlob' {
                if (Test-Path -LiteralPath $t.Parent -PathType Container) {
                    $gci = @{ LiteralPath=$t.Parent; Filter=$t.Pattern; Force=$true; ErrorAction='SilentlyContinue' }
                    if ($t.Depth -gt 0) { $gci['Recurse'] = $true; $gci['Depth'] = $t.Depth }
                    foreach ($h in @(Get-ChildItem @gci)) {
                        if (Test-IsOwnToolArtifact -Path $h.FullName) { continue }
                        if ($h.PSIsContainer) {
                            $s = Get-DirStats $h.FullName
                            Add-Unique (New-CleanItem -Group $t.Group -Desc $t.Desc -Kind 'Dir' -OpsPath $h.FullName -Display $h.FullName -Bytes $s.Bytes -Files $s.Files)
                        } else {
                            $itemGroup = $t.Group
                            $itemKind  = 'File'
                            $itemDesc  = $t.Desc
                            if ($h.Name -match '(?i)^WisprFlow(Setup|Installer).*\.exe$') {
                                $itemGroup = 'APP'
                                $itemKind  = 'Installer'
                                $itemDesc  = 'Wispr Flow setup executable in Temp'
                            }
                            Add-Unique (New-CleanItem -Group $itemGroup -Desc $itemDesc -Kind $itemKind -OpsPath $h.FullName -Display $h.FullName -Bytes ([double]$h.Length) -Files 1)
                        }
                    }
                }
            }

            'RegKeyGlob' {
                if (Test-Path -LiteralPath $t.Parent) {
                    foreach ($c in @(Get-ChildItem -LiteralPath $t.Parent -ErrorAction SilentlyContinue)) {
                        if ($c.PSChildName -like $t.Pattern) {
                            Add-Unique (New-CleanItem -Group $t.Group -Desc $t.Desc -Kind 'RegKey' -OpsPath $c.PSPath -Display $c.Name)
                        }
                    }
                }
            }

            'RegValueScan' {
                foreach ($m in (Get-RegValueMatches -Key $t.Key -Desc $t.Desc)) { Add-Unique $m }
            }

            'RegKeyValueDataGlob' {
                if (Test-Path -LiteralPath $t.Parent) {
                    $hits = New-Object System.Collections.Generic.List[string]
                    foreach ($c in @(Get-ChildItem -LiteralPath $t.Parent -ErrorAction SilentlyContinue)) {
                        $v = Get-ItemProperty -LiteralPath $c.PSPath -ErrorAction SilentlyContinue
                        if (-not $v) { continue }
                        $match = $false
                        foreach ($pp in $v.PSObject.Properties) {
                            if ($pp.Name -match '^(PSPath|PSParentPath|PSChildName|PSDrive|PSProvider)$') { continue }
                            if ($pp.Value -is [string] -and $pp.Value -match '(?i)wispr') { $match = $true; break }
                            if ($pp.Value -is [byte[]]) {
                                $u = [Text.Encoding]::Unicode.GetString($pp.Value)
                                if ($u -match '(?i)wispr') { $match = $true; break }
                                $a = [Text.Encoding]::ASCII.GetString($pp.Value)
                                if ($a -match '(?i)wispr') { $match = $true; break }
                            }
                        }
                        if ($match) { $hits.Add($c.PSPath) }
                    }
                    if ($hits.Count -gt 0) {
                        Add-Unique (New-CleanItem -Group $t.Group `
                            -Desc $t.Desc `
                            -Kind 'RegKeyList' -OpsPath $t.Parent `
                            -Display ('{0} audio mixer policy key(s) referencing Wispr Flow' -f $hits.Count) `
                            -List $hits.ToArray())
                    }
                }
            }
        }
    }

    foreach ($bm in (Get-BrowserMatches)) { Add-Unique $bm }
    foreach ($cm in (Get-ConsentStoreMatches)) { Add-Unique $cm }
    foreach ($u  in (Get-UninstallMatches -AppIsInstalled $AppStatus.IsInstalled)) { Add-Unique $u }
    foreach ($st in (Get-ScheduledTaskMatches)) { Add-Unique $st }

    # Sort strictly by group order, then largest items first
    $ordered = New-Object System.Collections.Generic.List[object]
    foreach ($g in $script:GroupOrder) {
        $groupItems = @($found | Where-Object { $_.Group -eq $g } | Sort-Object -Property @{ Expression='Bytes'; Descending=$true }, @{ Expression='Display'; Descending=$false })
        foreach ($gi in $groupItems) { $ordered.Add($gi) }
    }
    return $ordered
}

# =============================================================================
#  UI & REPORTING (ENGLISH CONSOLE)
# =============================================================================

function Get-KindTag {
    param([string]$Kind)
    switch ($Kind) {
        'Dir'         { return '[DIR ]' }
        'File'        { return '[FILE]' }
        'Installer'   { return '[INST]' }
        'BrowserDir'  { return '[WEB ]' }
        'BrowserFile' { return '[WEB ]' }
        'RegKey'      { return '[REG ]' }
        'RegKeyList'  { return '[REG*]' }
        'RegValue'    { return '[VAL ]' }
        'Task'        { return '[TASK]' }
        default       { return '[ITEM]' }
    }
}

function Get-KindColor {
    param([string]$Kind)
    switch ($Kind) {
        'Dir'         { return 'White' }
        'Installer'   { return 'Magenta' }
        'BrowserDir'  { return 'Cyan' }
        'BrowserFile' { return 'Cyan' }
        'RegKey'      { return 'Gray' }
        'RegKeyList'  { return 'Gray' }
        'RegValue'    { return 'Gray' }
        'Task'        { return 'Yellow' }
        default       { return 'White' }
    }
}

function Get-GroupHighlights {
    param([string]$Group, $Items)
    if (-not $Items -or $Items.Count -eq 0) { return '(none found)' }

    $tags = New-Object System.Collections.Generic.List[string]
    $addTag = {
        param([string]$Label)
        if ($Label -and -not $tags.Contains($Label)) { $tags.Add($Label) }
    }

    foreach ($it in $Items) {
        switch ($Group) {
            'APP' {
                if ($it.Kind -eq 'Installer') { & $addTag 'Setup exe' }
                elseif ($it.Display -match '(?i)AppData\\Roaming\\Wispr Flow') { & $addTag 'AppData DB' }
                elseif ($it.Display -match '(?i)AppData\\Local\\WisprFlow') { & $addTag 'Install dir' }
                elseif ($it.Display -match '(?i)Program Files') { & $addTag 'Program Files' }
                elseif ($it.Display -match '(?i)ProgramData') { & $addTag 'ProgramData' }
                else { & $addTag 'Legacy data' }
            }
            'TEMP' {
                if ($it.Display -match '(?i)\\Startup\\') { & $addTag 'Startup' }
                elseif ($it.Display -match '(?i)\\Start Menu\\') { & $addTag 'Start Menu' }
                elseif ($it.Display -match '(?i)\\Desktop\\') { & $addTag 'Desktop' }
                elseif ($it.Display -match '(?i)\\TaskBar\\') { & $addTag 'Taskbar' }
                elseif ($it.Display -match '(?i)\\CrashDumps\\') { & $addTag 'CrashDumps' }
                elseif ($it.Display -match '(?i)\\WER\\') { & $addTag 'WER' }
                elseif ($it.Display -match '(?i)\\Prefetch\\') { & $addTag 'Prefetch' }
                elseif ($it.Display -match '(?i)\\Recent\\') { & $addTag 'Recent' }
                elseif ($it.Display -match '(?i)\\Temp\\') { & $addTag 'Temp' }
                else { & $addTag 'Shortcuts/Cache' }
            }
            'BROWSER' {
                if ($it.Desc -match '^([^\s]+(?:\s+GX)?)\s+site storage') { & $addTag $Matches[1] }
                else { & $addTag 'Site storage' }
            }
            'REGISTRY' {
                if ($it.IsUninstallEntry) { & $addTag 'Uninstall' }
                elseif ($it.Kind -eq 'Task') { & $addTag 'Tasks' }
                elseif ($it.Kind -eq 'RegKeyList') { & $addTag 'Audio policy' }
                elseif ($it.Display -match '(?i)Classes\\') { & $addTag 'Protocols' }
                elseif ($it.Display -match '(?i)MuiCache') { & $addTag 'MuiCache' }
                elseif ($it.Display -match '(?i)AppCompatFlags') { & $addTag 'AppCompat' }
                elseif ($it.Display -match '(?i)ConsentStore') { & $addTag 'Permissions' }
                elseif ($it.Display -match '(?i)RunNotification|RunOnce|\\Run\b|StartupApproved') { & $addTag 'Autostart' }
                else { & $addTag 'Shell/System' }
            }
        }
    }

    $joined = ($tags | Select-Object -First 3) -join ', '
    if ($tags.Count -gt 3) { $joined += ', ...' }
    if ($joined.Length -gt 38) { $joined = $joined.Substring(0, 35) + '...' }
    return $joined
}

function Show-BannerHeader {
    param($AppStatus)

    try { Clear-Host } catch { }

    $isAdmin = Test-Admin
    $userId  = '{0}\{1}' -f $env:USERDOMAIN, $env:USERNAME
    $bar     = '=' * 80
    $subBar  = '-' * 80

    Write-Host $bar -ForegroundColor Cyan
    Write-Host '  WISPR FLOW CLEANER' -ForegroundColor Cyan
    Write-Host '  Scan-first deep removal & trace inspector (read-only until confirmed)' -ForegroundColor DarkGray
    Write-Host $bar -ForegroundColor Cyan
    Write-Host ('  Scan Time    : {0:yyyy-MM-dd HH:mm:ss}' -f (Get-Date))
    Write-Host ('  User Profile : {0}  ({1})' -f $userId, $env:USERPROFILE)
    if ($isAdmin) {
        Write-Host '  Privileges   : Administrator (Full Access)' -ForegroundColor Green
    } else {
        Write-Host '  Privileges   : Standard User (ProgramData/Prefetch/HKLM may be skipped)' -ForegroundColor Yellow
    }

    if ($AppStatus.IsInstalled) {
        $verTxt = if ($AppStatus.Version) { "v$($AppStatus.Version)" } else { 'version unknown' }
        $procTxt = if ($AppStatus.ProcessCount -gt 0) { " | $($AppStatus.ProcessCount) process(es) running" } else { '' }
        Write-Host ("  App Status   : [!] STILL INSTALLED ($verTxt)$procTxt") -ForegroundColor Yellow
    } else {
        Write-Host '  App Status   : [OK] NOT INSTALLED (leftovers only)' -ForegroundColor Green
    }
    Write-Host ('  Log File     : {0}' -f $script:Log) -ForegroundColor DarkGray
    Write-Host $subBar -ForegroundColor DarkGray
}

function Show-Report {
    param($Found, $AppStatus, [bool]$DetailedView = $false)

    Show-BannerHeader -AppStatus $AppStatus

    if ($Found.Count -eq 0) {
        Write-Host ''
        Write-Host '  [OK] System is clean! No Wispr Flow files or traces were found.' -ForegroundColor Green
        Write-Host ''
        return
    }

    $bar = '=' * 80
    $totalBytes = [double]0
    foreach ($f in $Found) { $totalBytes += $f.Bytes }

    if (-not $DetailedView) {
        Write-Host ''
        Write-Host '  DETECTED OVERVIEW  (compact summary - press [D] to inspect full paths)' -ForegroundColor Yellow
        Write-Host ('  ' + ('-' * 78)) -ForegroundColor DarkGray
        Write-Host '    Category              Items       Size   Highlights' -ForegroundColor DarkGray
        Write-Host '    --------------------  -----  ---------   --------------------------------------' -ForegroundColor DarkGray

        $catNum = 0
        foreach ($g in $script:GroupOrder) {
            $catNum++
            $items = @($Found | Where-Object { $_.Group -eq $g })
            $gBytes = [double]0
            foreach ($it in $items) { $gBytes += $it.Bytes }

            $title   = '[{0}] {1}' -f $catNum, $script:GroupTitles[$g]
            $sizeTxt = if ($g -eq 'REGISTRY') { '       --' } else { Format-Size $gBytes }
            $hiTxt   = Get-GroupHighlights -Group $g -Items $items

            $rowColor = if ($items.Count -gt 0) { 'White' } else { 'DarkGray' }
            $hiColor  = if ($items.Count -gt 0) { 'Gray' } else { 'DarkGray' }

            Write-Host ('    {0,-21} {1,5}  ' -f $title, $items.Count) -NoNewline -ForegroundColor $rowColor
            Write-Host ('{0,9}   ' -f $sizeTxt) -NoNewline -ForegroundColor $(if ($items.Count -gt 0) { 'Cyan' } else { 'DarkGray' })
            Write-Host $hiTxt -ForegroundColor $hiColor
        }

        Write-Host '    --------------------  -----  ---------   --------------------------------------' -ForegroundColor DarkGray
        Write-Host ('    TOTAL                 {0,5}  {1,9}   View mode: SUMMARY' -f $Found.Count, (Format-Size $totalBytes)) -ForegroundColor Green
        Write-Host ''
        if ($AppStatus.IsInstalled) {
            Write-Host '  [i] Tip: Run [U] Official Uninstaller first, or [D] to inspect all paths.' -ForegroundColor DarkYellow
            Write-Host ''
        }
        return
    }

    $idx = 0
    $groupTotals = @{}
    foreach ($g in $script:GroupOrder) { $groupTotals[$g] = [pscustomobject]@{ Count=0; Bytes=[double]0 } }

    foreach ($g in $script:GroupOrder) {
        $items = @($Found | Where-Object { $_.Group -eq $g })
        if ($items.Count -eq 0) { continue }

        $gBytes = [double]0
        foreach ($it in $items) { $gBytes += $it.Bytes }
        $groupTotals[$g] = [pscustomobject]@{ Count=$items.Count; Bytes=$gBytes }

        $title = $script:GroupTitles[$g]
        $sizeSuffix = if ($g -eq 'REGISTRY') { '' } else { ('  |  {0}' -f (Format-Size $gBytes)) }
        Write-Host ''
        Write-Host ('  [{0}] ({1} item{2}{3})' -f $title, $items.Count, $(if ($items.Count -eq 1) { '' } else { 's' }), $sizeSuffix) -ForegroundColor Yellow
        Write-Host ('  ' + ('-' * 78)) -ForegroundColor DarkGray

        foreach ($f in $items) {
            $idx++
            $tag  = Get-KindTag $f.Kind
            $col  = Get-KindColor $f.Kind
            $size = if ($f.Bytes -gt 0 -or $f.Kind -in @('Dir', 'File', 'Installer', 'BrowserDir', 'BrowserFile')) { Format-Size $f.Bytes } else { '   --   ' }

            Write-Host ('  {0,3}. ' -f $idx) -NoNewline -ForegroundColor DarkGray
            Write-Host ('{0} ' -f $tag) -NoNewline -ForegroundColor $col
            Write-Host ('{0,9}  ' -f $size) -NoNewline -ForegroundColor Cyan
            Write-Host $f.Display -ForegroundColor White

            $detail = $f.Desc
            if ($f.Files -gt 1) { $detail = ('{0} ({1:N0} files)' -f $detail, $f.Files) }
            $descColor = if ($f.IsUninstallEntry -and $AppStatus.IsInstalled) { 'DarkYellow' } else { 'DarkGray' }
            Write-Host ('                         {0}' -f $detail) -ForegroundColor $descColor
        }
    }

    Write-Host ''
    Write-Host $bar -ForegroundColor Green
    Write-Host ('  SUMMARY : {0} item(s) found   |   Reclaimable space: {1}' -f $Found.Count, (Format-Size $totalBytes)) -ForegroundColor Green
    Write-Host ('    APP & DATA: {0} ({1})  |  SHORTCUTS & TEMP: {2} ({3})  |  BROWSER: {4} ({5})  |  REGISTRY: {6}' -f `
        (Format-Size $groupTotals['APP'].Bytes),     $groupTotals['APP'].Count, `
        (Format-Size $groupTotals['TEMP'].Bytes),    $groupTotals['TEMP'].Count, `
        (Format-Size $groupTotals['BROWSER'].Bytes), $groupTotals['BROWSER'].Count, `
        $groupTotals['REGISTRY'].Count) -ForegroundColor DarkGreen
    Write-Host $bar -ForegroundColor Green
    Write-Host ''
}

# =============================================================================
#  CUSTOM SELECTION & ACTIONS
# =============================================================================

function Resolve-SelectionInput {
    param([string]$InputText, [int]$MaxCount)

    $t = $InputText.Trim()
    if (-not $t -or $t -match '^(?i)(c|cancel|q|back)$') {
        return [pscustomobject]@{ Cancelled = $true; Indices = @(); Error = '' }
    }

    $selected = New-Object 'System.Collections.Generic.HashSet[int]'
    $tokens = $t -split '[\s,]+' | Where-Object { $_ -ne '' }

    foreach ($tok in $tokens) {
        if ($tok -match '^(?i)all$') {
            for ($i = 1; $i -le $MaxCount; $i++) { [void]$selected.Add($i) }
            continue
        }
        if ($tok -match '^-(\d+)-(\d+)$') {
            $a = [int]$Matches[1]; $b = [int]$Matches[2]
            if ($a -lt 1 -or $b -lt 1 -or $a -gt $MaxCount -or $b -gt $MaxCount) {
                return [pscustomobject]@{ Cancelled=$false; Indices=@(); Error="Range '$tok' is out of bounds (1-$MaxCount)." }
            }
            $lo = [Math]::Min($a, $b); $hi = [Math]::Max($a, $b)
            for ($i = $lo; $i -le $hi; $i++) { [void]$selected.Remove($i) }
            continue
        }
        if ($tok -match '^-(\d+)$') {
            $n = [int]$Matches[1]
            if ($n -lt 1 -or $n -gt $MaxCount) {
                return [pscustomobject]@{ Cancelled=$false; Indices=@(); Error="Exclusion '$tok' is out of bounds (1-$MaxCount)." }
            }
            [void]$selected.Remove($n)
            continue
        }
        if ($tok -match '^(\d+)-(\d+)$') {
            $a = [int]$Matches[1]; $b = [int]$Matches[2]
            if ($a -lt 1 -or $b -lt 1 -or $a -gt $MaxCount -or $b -gt $MaxCount) {
                return [pscustomobject]@{ Cancelled=$false; Indices=@(); Error="Range '$tok' is out of bounds (1-$MaxCount)." }
            }
            $lo = [Math]::Min($a, $b); $hi = [Math]::Max($a, $b)
            for ($i = $lo; $i -le $hi; $i++) { [void]$selected.Add($i) }
            continue
        }
        if ($tok -match '^\d+$') {
            $n = [int]$tok
            if ($n -lt 1 -or $n -gt $MaxCount) {
                return [pscustomobject]@{ Cancelled=$false; Indices=@(); Error="Item '$tok' is out of bounds (1-$MaxCount)." }
            }
            [void]$selected.Add($n)
            continue
        }
        return [pscustomobject]@{ Cancelled=$false; Indices=@(); Error="Invalid token '$tok'. Use e.g. '1,3,5-8' or 'all -9'." }
    }

    if ($selected.Count -eq 0) {
        return [pscustomobject]@{ Cancelled=$false; Indices=@(); Error='No items remained after exclusions.' }
    }

    return [pscustomobject]@{ Cancelled=$false; Indices=@($selected | Sort-Object); Error='' }
}

function Remove-SingleRegistryValue {
    param([string]$OpsPath, [string]$ValueName)
    if ($ValueName -eq '(default)') {
        $regExePath = $OpsPath -replace '^HKCU:\\', 'HKCU\' -replace '^HKLM:\\', 'HKLM\'
        $proc = Start-Process -FilePath "$env:SystemRoot\System32\reg.exe" -ArgumentList @('delete', $regExePath, '/ve', '/f') -NoNewWindow -Wait -PassThru
        if ($proc.ExitCode -ne 0) { throw "reg.exe delete /ve exited with code $($proc.ExitCode)" }
        return
    }
    Remove-ItemProperty -LiteralPath $OpsPath -Name $ValueName -Force -ErrorAction Stop
}

function Invoke-Clean {
    param($Items, [string]$Label, $AppStatus)

    $Items = @($Items | Where-Object { $_ })
    if ($Items.Count -eq 0) {
        Write-Host ''
        Write-Host '  Nothing in that selection to clean.' -ForegroundColor Yellow
        Start-Sleep -Seconds 1
        return
    }

    Write-Host ''
    Write-Host ('  ' + ('-' * 76)) -ForegroundColor Red
    Write-Host ('  ABOUT TO PERMANENTLY DELETE  [{0}]  ({1} item{2})' -f $Label, $Items.Count, $(if ($Items.Count -eq 1) { '' } else { 's' })) -ForegroundColor Red
    Write-Host ('  ' + ('-' * 76)) -ForegroundColor Red

    $total = [double]0
    $hasUninstallWhileInstalled = $false
    foreach ($it in $Items) {
        $tag  = Get-KindTag $it.Kind
        $size = if ($it.Bytes -gt 0) { Format-Size $it.Bytes } else { '  --  ' }
        Write-Host ('   {0} {1,9}  {2}' -f $tag, $size, $it.Display) -ForegroundColor White
        $total += $it.Bytes
        if ($it.IsUninstallEntry -and $AppStatus.IsInstalled) { $hasUninstallWhileInstalled = $true }
    }

    Write-Host ''
    Write-Host ('  Estimated space to free : {0}' -f (Format-Size $total)) -ForegroundColor Yellow
    Write-Host '  Deletion is PERMANENT (items do NOT go to the Recycle Bin).' -ForegroundColor Yellow
    if ($hasUninstallWhileInstalled) {
        Write-Host '  [!] WARNING: Selection includes Windows Uninstall entry while Wispr Flow is still installed.' -ForegroundColor DarkYellow
    }
    $procsNow = Get-FlowProcesses
    if ($procsNow.Count -gt 0) {
        Write-Host ('  [!] NOTE: {0} running Wispr Flow process(es) will be closed automatically after you confirm.' -f $procsNow.Count) -ForegroundColor DarkYellow
    }
    Write-Host ''

    $confirm = Read-Host '  Type YES and press Enter to delete (anything else cancels)'
    if ($confirm -notmatch '^\s*yes\s*$') {
        Write-Host ''
        Write-Host '  Cancelled. Nothing was stopped or deleted.' -ForegroundColor Yellow
        Write-Log ('CANCELLED: {0}' -f $Label)
        Start-Sleep -Seconds 1
        return
    }

    # Stop processes ONLY after explicit YES confirmation
    if ((Get-FlowProcesses).Count -gt 0) {
        Write-Host ''
        Write-Host '  Closing running Wispr Flow processes...' -ForegroundColor Yellow
        $stopRes = Stop-FlowProcessesSafely
        if ($stopRes.Stopped) {
            Write-Host '  Processes closed.' -ForegroundColor Green
        } else {
            Write-Host ('  [!] {0} process(es) still running - some files may remain locked.' -f $stopRes.Remaining) -ForegroundColor Red
        }
    }

    Write-Host ''
    $freeBefore = Get-TotalFreeSpace
    $ok = 0; $fail = 0; $skipped = 0; $freedBytes = [double]0

    foreach ($it in $Items) {
        try {
            if ($it.Kind -in @('Dir', 'File', 'Installer', 'BrowserDir', 'BrowserFile') -and (Test-IsOwnToolArtifact -Path $it.OpsPath)) {
                $skipped++
                Write-Host ('   [SKIP] {0}  (protected tool artifact)' -f $it.Display) -ForegroundColor DarkYellow
                Write-Log ('SKIPPED (protected): {0}' -f $it.Display)
                continue
            }

            switch ($it.Kind) {
                'RegValue' {
                    Remove-SingleRegistryValue -OpsPath $it.OpsPath -ValueName $it.ValueName
                }
                'RegKeyList' {
                    foreach ($cp in @($it.List)) {
                        if (-not $cp) { continue }
                        try {
                            Remove-Item -LiteralPath $cp -Recurse -Force -ErrorAction Stop
                        } catch {
                            Write-Host ('          [!] Could not remove sub-entry: {0}' -f $cp) -ForegroundColor DarkRed
                            Write-Log ('PARTIAL FAIL: {0} :: {1}' -f $cp, $_.Exception.Message)
                        }
                    }
                }
                'Task' {
                    Unregister-ScheduledTask -TaskName $it.ValueName -TaskPath $it.OpsPath -Confirm:$false -ErrorAction Stop
                }
                default {
                    Remove-Item -LiteralPath $it.OpsPath -Recurse -Force -ErrorAction Stop
                }
            }

            # Verify removal
            $gone = $false
            switch ($it.Kind) {
                'RegValue' {
                    $still = (Get-ItemProperty -LiteralPath $it.OpsPath -ErrorAction SilentlyContinue).PSObject.Properties |
                             Where-Object { $_.Name -eq $it.ValueName }
                    $gone = (-not $still)
                }
                'RegKeyList' {
                    $remaining = @(@($it.List) | Where-Object { $_ -and (Test-Path -LiteralPath $_) })
                    $gone = ($remaining.Count -eq 0)
                }
                'Task' {
                    $stillTask = Get-ScheduledTask -TaskName $it.ValueName -TaskPath $it.OpsPath -ErrorAction SilentlyContinue
                    $gone = (-not $stillTask)
                }
                default {
                    $gone = (-not (Test-Path -LiteralPath $it.OpsPath))
                }
            }

            if ($gone) {
                $ok++; $freedBytes += $it.Bytes
                Write-Host ('   [OK]   {0}' -f $it.Display) -ForegroundColor Green
                Write-Log ('DELETED: {0}' -f $it.Display)
            } else {
                $fail++
                Write-Host ('   [FAIL] {0}  (still present)' -f $it.Display) -ForegroundColor Red
                Write-Log ('FAILED (still present): {0}' -f $it.Display)
            }
        } catch {
            $fail++
            Write-Host ('   [FAIL] {0}' -f $it.Display) -ForegroundColor Red
            Write-Host ('          {0}' -f $_.Exception.Message) -ForegroundColor DarkRed
            Write-Log ('FAILED: {0} :: {1}' -f $it.Display, $_.Exception.Message)
        }
    }

    $freeAfter = Get-TotalFreeSpace
    $actual = $freeAfter - $freeBefore

    Write-Host ''
    Write-Host ('  ' + ('=' * 76)) -ForegroundColor Cyan
    Write-Host ('  DONE : Deleted {0}, Failed {1}, Skipped {2}' -f $ok, $fail, $skipped) -ForegroundColor $(if ($fail -gt 0) { 'Yellow' } else { 'Green' })
    Write-Host ('  Expected freed       : {0}' -f (Format-Size $freedBytes))
    Write-Host ('  Fixed-drive delta    : {0}  (approx; background writes affect this)' -f (Format-Size $actual))
    Write-Host ('  Fixed-drive free now : {0:N2} GB' -f ($freeAfter / 1GB))
    Write-Host ('  Log file             : {0}' -f $script:Log) -ForegroundColor DarkGray
    Write-Host ('  ' + ('=' * 76)) -ForegroundColor Cyan
    Write-Log ('SUMMARY: {0} -> deleted {1}, failed {2}, skipped {3}, expected {4}, actual {5}' -f $Label, $ok, $fail, $skipped, $freedBytes, $actual)

    Write-Host ''
    [void](Read-Host '  Press Enter to re-scan and return to menu')
}

function Invoke-CategoryMenu {
    param($Found, $AppStatus)

    while ($true) {
        Write-Host ''
        Write-Host '  CLEAN BY CATEGORY' -ForegroundColor Cyan
        $map = @{}
        $num = 0
        foreach ($g in $script:GroupOrder) {
            $num++
            $items = @($Found | Where-Object { $_.Group -eq $g })
            $sum = [double]0; foreach ($it in $items) { $sum += $it.Bytes }
            $map["$num"] = @{ Group=$g; Items=$items; Title=$script:GroupTitles[$g] }
            $extra = if ($g -eq 'REGISTRY') { "$($items.Count) item(s)" } else { "$($items.Count) item(s), $(Format-Size $sum)" }
            $color = if ($items.Count -gt 0) { 'White' } else { 'DarkGray' }
            Write-Host ('    [{0}] {1,-18} ({2})' -f $num, $script:GroupTitles[$g], $extra) -ForegroundColor $color
        }
        $nonReg = @($Found | Where-Object { $_.Group -ne 'REGISTRY' })
        Write-Host ('    [A] All Files & Data   (APP + SHORTCUTS + BROWSER, {0} item(s))' -f $nonReg.Count)
        Write-Host '    [0] Back to main menu'
        Write-Host ''

        $pick = (Read-Host '  Select category [1-4, A, 0]').Trim()
        if ($pick -eq '0' -or $pick -eq '') { return $false }
        if ($pick -match '^(?i)a$') {
            Invoke-Clean -Items $nonReg -Label 'ALL FILES & DATA' -AppStatus $AppStatus
            return $true
        }
        if ($map.ContainsKey($pick)) {
            $entry = $map[$pick]
            Invoke-Clean -Items $entry.Items -Label $entry.Title -AppStatus $AppStatus
            return $true
        }
        Write-Host '  Invalid selection.' -ForegroundColor Red
    }
}

function Invoke-CustomSelection {
    param($Found, $AppStatus, [bool]$IsDetailedView = $false)

    if ($Found.Count -eq 0) {
        Write-Host '  No items available to select.' -ForegroundColor Yellow
        return $false
    }

    if (-not $IsDetailedView) {
        Show-Report -Found $Found -AppStatus $AppStatus -DetailedView $true
    }

    Write-Host ''
    Write-Host '  CUSTOM SELECTION' -ForegroundColor Cyan
    Write-Host '    Examples:  1,3,5-8   |   all -9   |   1-10 -4   |   c (cancel)' -ForegroundColor DarkGray
    Write-Host ''

    while ($true) {
        $raw = Read-Host ('  Enter item numbers (1-{0})' -f $Found.Count)
        $res = Resolve-SelectionInput -InputText $raw -MaxCount $Found.Count
        if ($res.Cancelled) { return $false }
        if ($res.Error) {
            Write-Host ('  [!] {0}' -f $res.Error) -ForegroundColor Red
            continue
        }
        $chosen = foreach ($idx in $res.Indices) { $Found[$idx - 1] }
        Invoke-Clean -Items $chosen -Label ('CUSTOM ({0} items)' -f $chosen.Count) -AppStatus $AppStatus
        return $true
    }
}

function Invoke-OfficialUninstall {
    param($AppStatus)

    $cmdRaw = if ($AppStatus.QuietUninstallCmd) { $AppStatus.QuietUninstallCmd } else { $AppStatus.UninstallCmd }
    $parsed = Split-CommandLine $cmdRaw
    if (-not $parsed -or -not (Test-Path -LiteralPath $parsed.FilePath -PathType Leaf) -or ($parsed.FilePath -notmatch '(?i)wispr')) {
        Write-Host ''
        Write-Host '  [!] Official uninstaller executable was not found.' -ForegroundColor Red
        Start-Sleep -Seconds 2
        return $false
    }

    Write-Host ''
    Write-Host '  OFFICIAL WISPR FLOW UNINSTALLER' -ForegroundColor Yellow
    Write-Host ('    Command : "{0}" {1}' -f $parsed.FilePath, $parsed.Arguments) -ForegroundColor White
    Write-Host '    This removes the app binaries and official Uninstall entry cleanly,' -ForegroundColor DarkGray
    Write-Host '    leaving only leftovers (database/caches) for you to review afterwards.' -ForegroundColor DarkGray
    Write-Host ''

    $confirm = Read-Host '  Type YES to launch the official uninstaller (anything else cancels)'
    if ($confirm -notmatch '^\s*yes\s*$') {
        Write-Host '  Cancelled.' -ForegroundColor Yellow
        Start-Sleep -Seconds 1
        return $false
    }

    if ((Get-FlowProcesses).Count -gt 0) {
        Write-Host '  Closing running Wispr Flow processes...' -ForegroundColor Yellow
        [void](Stop-FlowProcessesSafely)
    }

    try {
        Write-Host '  Running official uninstaller...' -ForegroundColor Cyan
        $spArgs = @{ FilePath = $parsed.FilePath; Wait = $true; PassThru = $true }
        if ($parsed.Arguments) { $spArgs['ArgumentList'] = $parsed.Arguments }
        $proc = Start-Process @spArgs
        Start-Sleep -Seconds 2
        Write-Host ('  Official uninstaller finished (exit code: {0}).' -f $proc.ExitCode) -ForegroundColor Green
        Write-Log ('OFFICIAL UNINSTALL: "{0}" {1} -> exit {2}' -f $parsed.FilePath, $parsed.Arguments, $proc.ExitCode)
    } catch {
        Write-Host ('  [FAIL] Failed to run official uninstaller: {0}' -f $_.Exception.Message) -ForegroundColor Red
        Write-Log ('OFFICIAL UNINSTALL FAILED: {0}' -f $_.Exception.Message)
    }

    Write-Host ''
    [void](Read-Host '  Press Enter to re-scan leftovers')
    return $true
}

# =============================================================================
#  ENTRY POINT & MAIN LOOP
# =============================================================================

function Invoke-RefreshReport {
    param([bool]$DetailedView = $false)
    $status = Get-InstalledAppStatus
    $items  = Invoke-Scan -AppStatus $status
    Show-Report -Found $items -AppStatus $status -DetailedView $DetailedView
    return [pscustomobject]@{ Status = $status; Found = $items }
}

$script:ViewDetailed = [bool]$Detailed
$state     = Invoke-RefreshReport -DetailedView $script:ViewDetailed
$appStatus = $state.Status
$found     = $state.Found

if ($ScanOnly) { return }

while ($true) {
    $hasUninstaller = ($appStatus.IsInstalled -and ($appStatus.QuietUninstallCmd -or $appStatus.UninstallCmd))
    $hasItems       = ($found.Count -gt 0)

    Write-Host '  ACTIONS' -ForegroundColor Cyan
    if ($hasItems) {
        $toggleLabel = if ($script:ViewDetailed) { 'Switch to Compact Summary' } else { "View Detected Paths       ($($found.Count) items)" }
        Write-Host ('    [D] {0}' -f $toggleLabel) -ForegroundColor Cyan
        Write-Host ('    [1] Clean EVERYTHING          ({0} item{1})' -f $found.Count, $(if ($found.Count -eq 1) { '' } else { 's' }))
        Write-Host '    [2] Clean by Category         (APP & DATA / SHORTCUTS / BROWSER / REGISTRY)'
        Write-Host '    [3] Custom Selection          (pick numbers/ranges, e.g. 1,3,5-8 or all -9)'
    }
    if ($hasUninstaller) {
        Write-Host '    [U] Run Official Uninstaller  (recommended first while Wispr Flow is installed)' -ForegroundColor Yellow
    }
    Write-Host '    [4] Re-scan'
    Write-Host '    [0] Exit without deleting'
    Write-Host ''

    $keysHint = New-Object System.Collections.Generic.List[string]
    if ($hasItems) { $keysHint.Add('D'); $keysHint.Add('1-3') }
    if ($hasUninstaller) { $keysHint.Add('U') }
    $keysHint.Add('4')
    $keysHint.Add('0')
    $choice = (Read-Host ('  Choose [{0}]' -f ($keysHint -join ', '))).Trim()

    $shouldRefresh = $false
    switch -Regex ($choice) {
        '^(?i)d$' {
            if ($hasItems) {
                $script:ViewDetailed = -not $script:ViewDetailed
                Show-Report -Found $found -AppStatus $appStatus -DetailedView $script:ViewDetailed
            } else {
                Write-Host '  No items detected to inspect.' -ForegroundColor Yellow
            }
        }
        '^1$' {
            if ($hasItems) {
                Invoke-Clean -Items $found -Label 'EVERYTHING' -AppStatus $appStatus
                $shouldRefresh = $true
            } else {
                Write-Host '  Nothing to clean.' -ForegroundColor Yellow
            }
        }
        '^2$' {
            if ($hasItems) {
                $shouldRefresh = Invoke-CategoryMenu -Found $found -AppStatus $appStatus
            } else {
                Write-Host '  Nothing to clean.' -ForegroundColor Yellow
            }
        }
        '^3$' {
            if ($hasItems) {
                $shouldRefresh = Invoke-CustomSelection -Found $found -AppStatus $appStatus -IsDetailedView $script:ViewDetailed
            } else {
                Write-Host '  Nothing to clean.' -ForegroundColor Yellow
            }
        }
        '^(?i)u$' {
            if ($hasUninstaller) {
                $shouldRefresh = Invoke-OfficialUninstall -AppStatus $appStatus
            } else {
                Write-Host '  Official uninstaller is not available (Wispr Flow is not installed).' -ForegroundColor Yellow
            }
        }
        '^4$' {
            $shouldRefresh = $true
        }
        '^(?i)(0|5|q|exit)$' {
            Write-Host ''
            Write-Host '  Exiting. Nothing further was modified.' -ForegroundColor Yellow
            Write-Log 'USER EXITED'
            return
        }
        default {
            Write-Host ''
            Write-Host '  Invalid choice.' -ForegroundColor Red
            Write-Host ''
        }
    }

    if ($shouldRefresh) {
        $state     = Invoke-RefreshReport -DetailedView $script:ViewDetailed
        $appStatus = $state.Status
        $found     = $state.Found
    }
}
