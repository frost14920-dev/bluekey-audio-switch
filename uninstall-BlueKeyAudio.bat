@echo off
chcp 65001 >nul
setlocal EnableDelayedExpansion
title BlueKey Audio Switch - Uninstall

REM ---- self-elevate ----
net session >nul 2>&1
if %errorlevel% neq 0 (
  echo [INFO] Admin required, requesting elevation...
  powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)

echo ============================================================
echo   BlueKey Audio Switch - Uninstall
echo ============================================================
echo.

REM ---- use the script's own uninstall if present ----
if exist "C:\BlueKeyAudio\BlueKeyAudio.ps1" (
  echo [1/2] Calling script uninstall (stop process / remove task / Run key / dir)...
  powershell -NoProfile -ExecutionPolicy Bypass -File "C:\BlueKeyAudio\BlueKeyAudio.ps1" -UninstallAutostart
) else (
  echo [1/2] C:\BlueKeyAudio\BlueKeyAudio.ps1 not found, skipping script uninstall.
)

REM ---- fallback manual cleanup ----
echo [2/2] Fallback cleanup of leftover tasks and directories...
powershell -NoProfile -Command "Unregister-ScheduledTask -TaskName 'ThinkVantageBlueKeyAudio' -Confirm:$false -ErrorAction SilentlyContinue; Unregister-ScheduledTask -TaskName 'ThinkVantageBlueKeyWinD' -Confirm:$false -ErrorAction SilentlyContinue; Unregister-ScheduledTask -TaskName 'ThinkVantageBlueKeyDisplayOff' -Confirm:$false -ErrorAction SilentlyContinue" >nul 2>&1
powershell -NoProfile -Command "Remove-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'ThinkVantageBlueKeyAudio' -ErrorAction SilentlyContinue; Remove-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'ThinkVantageBlueKeyWinD' -ErrorAction SilentlyContinue" >nul 2>&1

if exist "C:\BlueKeyAudio\" rmdir /s /q "C:\BlueKeyAudio\"

echo.
echo Uninstall complete.
echo.
pause
exit /b 0
