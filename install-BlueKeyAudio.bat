@echo off
chcp 65001 >nul
setlocal EnableDelayedExpansion
title BlueKey Audio Switch - Deploy

REM ============================================================
REM  BlueKey Audio Switch - one-click deploy
REM  For machines with PawnIO 2.0.0 driver AND EC blue-key
REM  coordinate (5,10) on the same EC mainboard (X210 and alike)
REM ============================================================

REM ---- 1. self-elevate (admin required) ----
net session >nul 2>&1
if %errorlevel% neq 0 (
  echo [INFO] Admin required, requesting elevation...
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)

echo ============================================================
echo   BlueKey Audio Switch - Deploy Wizard
echo ============================================================
echo.

REM ---- 2. locate script + module in this folder ----
set "SRC_PS1=%~dp0BlueKeyAudio.ps1"
set "SRC_MOD=%~dp0LpcIO-0.2.11.bin"
set "SRC_B64=%~dp0payload\LpcIO-0.2.11.bin.b64"

REM module ships as base64 in the git repo (binary files get corrupted by
REM text transports). Decode it back to the exact original bytes if absent.
if not exist "%SRC_MOD%" (
  if exist "%SRC_B64%" (
    echo [INFO] Decoding EC module from base64...
    certutil -decode "%SRC_B64%" "%SRC_MOD%" >nul 2>&1
    if exist "%SRC_MOD%" (echo    Decoded: LpcIO-0.2.11.bin) else (echo [WARN] certutil decode failed.)
  )
)

if not exist "%SRC_PS1%" (
  echo [ERROR] BlueKeyAudio.ps1 not found.
  echo         Put this .bat and BlueKeyAudio.ps1 in the same folder.
  goto :fail
)
if not exist "%SRC_MOD%" (
  echo [ERROR] LpcIO-0.2.11.bin not found.
  echo         Put this .bat and the module file in the same folder.
  goto :fail
)

REM ---- 3. check PawnIO driver ----
echo [1/5] Checking PawnIO driver...
set "DLL=%ProgramFiles%\PawnIO\PawnIOLib.dll"
if not exist "%DLL%" (
  echo.
  echo [ERROR] PawnIO driver not found: !DLL!
  echo.
  echo   This tool depends on the PawnIO kernel driver (v2.0.0) to read the EC.
  echo   Install PawnIO 2.0.0 on this machine first, then re-run this script.
  echo   The driver is NOT bundled in this package.
  echo.
  goto :fail
)
echo    PawnIO driver OK: !DLL!

REM ---- 4. copy payload to C:\BlueKeyAudio ----
echo [2/5] Copying files to C:\BlueKeyAudio ...
if not exist "C:\BlueKeyAudio\" mkdir "C:\BlueKeyAudio\"
copy /y "%SRC_PS1%" "C:\BlueKeyAudio\BlueKeyAudio.ps1" >nul
copy /y "%SRC_MOD%" "C:\BlueKeyAudio\LpcIO-0.2.11.bin" >nul
echo    Copied: BlueKeyAudio.ps1 + LpcIO-0.2.11.bin

REM ---- 5. environment self-check ----
echo [3/5] Environment self-check (PawnIO version + module hash)...
powershell -NoProfile -ExecutionPolicy Bypass -File "C:\BlueKeyAudio\BlueKeyAudio.ps1" -Check
if %errorlevel% neq 0 (
  echo.
  echo [ERROR] Self-check failed. Possible causes:
  echo   - PawnIO version is not 2.0.0
  echo   - LpcIO-0.2.11.bin hash mismatch (file corrupted/replaced)
  echo   - Not running as admin
  echo.
  goto :fail
)

REM ---- 6. register autostart ----
echo [4/5] Registering autostart (logon task + Run key)...
powershell -NoProfile -ExecutionPolicy Bypass -File "C:\BlueKeyAudio\BlueKeyAudio.ps1" -InstallRunKey
if %errorlevel% neq 0 (
  echo [ERROR] Autostart registration failed. Check if security software blocks it.
  goto :fail
)

REM ---- 7. start immediately ----
echo [5/5] Starting monitor...
powershell -NoProfile -Command "Start-ScheduledTask -TaskName ThinkVantageBlueKeyAudio" >nul 2>&1

echo.
echo ============================================================
echo   Deploy done!
echo.
echo   Press the blue key to test: an OSD should pop up near the
echo   bottom showing the device name, cycling through outputs.
echo.
echo   If nothing happens, troubleshoot in this order:
echo     1. BlueKeyAudio.ps1 -SampleOnce   (is row/col == 5,10 ?)
echo     2. Check log: C:\BlueKeyAudio\run.log
echo     3. List devices: BlueKeyAudio.ps1 -ListAudio
echo.
echo   Uninstall: run "uninstall-BlueKeyAudio.bat"
echo ============================================================
echo.
pause
exit /b 0

:fail
echo.
echo Deploy failed. Nothing was fully installed.
pause
exit /b 1
