@echo off
title SRTP scale agent - TEST (nothing is saved)
setlocal

rem First run on a new machine: there is no config yet. Make one from the example
rem and open it, rather than failing with an error nobody can act on.
if not exist "%~dp0scale-agent.config.json" (
  echo.
  echo   No config yet - creating one from the example.
  echo.
  copy /y "%~dp0scale-agent.config.example.json" "%~dp0scale-agent.config.json" >nul
  echo   Fill in these three things, save, close Notepad, then run this again:
  echo.
  echo     deviceKey   from the tracker, Admin tab, "Floor scale device key"
  echo     serial      from step 1
  echo     port        e.g. COM9
  echo.
  notepad "%~dp0scale-agent.config.json"
  echo   Config saved. Run this file again to test.
  echo.
  pause
  exit /b
)

echo.
echo   TEST RUN - nothing is written to the tracker.
echo.
echo   Put weight on the scale and take it off while this runs.
echo   You should see lines like:  POST (dry) liner = 158 lb
echo.
echo   Press Ctrl+C when you have seen enough.
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0scale-agent.ps1" -DryRun
echo.
pause
