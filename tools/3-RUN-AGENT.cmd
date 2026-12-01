@echo off
title SRTP scale agent - LIVE
setlocal

if not exist "%~dp0scale-agent.config.json" (
  echo.
  echo   There is no config yet. Run 2-TEST-NO-POSTING.cmd first - it will
  echo   create one and open it for you.
  echo.
  pause
  exit /b
)

echo.
echo   LIVE - weights are being saved to the tracker.
echo.
echo   Leave this window open. Closing it stops the agent.
echo   Once it is working, run 4-INSTALL-AS-SERVICE.cmd so it starts
echo   itself at boot and you never need this window again.
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0scale-agent.ps1"
echo.
echo   Agent stopped.
echo.
pause
