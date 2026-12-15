@echo off
REM ============================================================================
REM  Wispr Flow Cleaner - Launcher
REM  Required Notice: Copyright (c) 2026 Sizar-Dev (https://github.com/Sizar-Dev)
REM  License: PolyForm Noncommercial License 1.0.0 (see LICENSE)
REM  Double-click to run. Requests Administrator (UAC) once.
REM  Read-only scan runs first; nothing is deleted without confirmation.
REM ============================================================================

setlocal EnableExtensions
title Wispr Flow Cleaner
chcp 65001 >nul 2>&1

REM ---- Locate true 64-bit Windows PowerShell (avoids WOW64 redirection) ----
set "WFC_PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if exist "%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe" (
    set "WFC_PS=%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe"
)

REM ---- Always perform real admin check ----
fltmc >nul 2>&1
if not errorlevel 1 goto :run
net session >nul 2>&1
if not errorlevel 1 goto :run

REM ---- Prevent infinite UAC loop if already relaunched with --elevated ----
if /i "%~1"=="--elevated" (
    echo.
    echo   [!] Administrator privileges were not granted.
    echo       Continuing in Standard User mode ^(user profile data ^& HKCU^).
    echo.
    goto :run
)

echo.
echo   Administrator rights are recommended for complete cleanup
echo   ^(ProgramData, Prefetch, and HKLM registry entries^).
echo   A UAC prompt will appear now - click "Yes" to continue.
echo.

REM ---- Pass script path via env var so quotes/apostrophes/spaces never break ----
set "WFC_SELF=%~f0"
"%WFC_PS%" -NoProfile -ExecutionPolicy Bypass -Command "try { Start-Process -Verb RunAs -FilePath $env:WFC_SELF -ArgumentList '--elevated' -ErrorAction Stop } catch { exit 1 }"
if errorlevel 1 (
    echo.
    echo   UAC elevation was cancelled or denied.
    choice /c SE /n /m "  Press [S] to scan current user only (no Admin), or [E] to exit: "
    if errorlevel 2 exit /b 1
    if not errorlevel 1 exit /b 1
    goto :run
)
exit /b 0

:run
if not exist "%~dp0WisprFlowCleaner.ps1" (
    echo.
    echo   ERROR: WisprFlowCleaner.ps1 was not found.
    echo.
    echo   Keep both files together in the same folder:
    echo     WisprFlowCleaner.bat
    echo     WisprFlowCleaner.ps1
    echo.
    pause
    exit /b 1
)

"%WFC_PS%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0WisprFlowCleaner.ps1"

echo.
echo   Press any key to close this window...
pause >nul
endlocal
exit /b 0
