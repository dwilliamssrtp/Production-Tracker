@echo off
title SRTP scale agent - install
setlocal

rem Registering a task that runs as SYSTEM needs elevation. Rather than tell
rem someone to right-click and Run as administrator and hope they do, ask for
rem it here: Windows shows its own prompt and the script continues elevated.
net session >nul 2>&1
if errorlevel 1 (
  echo.
  echo   This step needs administrator rights. Windows will ask you to confirm.
  echo.
  powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
  exit /b
)

if not exist "%~dp0scale-agent.config.json" (
  echo.
  echo   There is no config yet. Run 2-TEST-NO-POSTING.cmd first.
  echo.
  pause
  exit /b
)

echo.
echo   Installing the agent so it starts at every boot...
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0scale-agent.ps1" -Install
echo.
echo   Starting it now...
powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-ScheduledTask -TaskName 'SRTP Scale Agent'"
echo.
echo   Done. The agent is running and will restart itself after a reboot.
echo.
echo   To check on it later:  open scale-agent.log in this folder.
echo   To stop it:            Task Scheduler, find 'SRTP Scale Agent'.
echo.
pause
