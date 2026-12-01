@echo off
title SRTP scale agent - setup
setlocal enabledelayedexpansion

:menu
cls
echo.
echo   SRTP FLOOR SCALE AGENT
echo   ======================
echo.
if exist "%~dp0scale-agent.config.json" (
  echo   Config:  found
) else (
  echo   Config:  NOT SET UP YET  - start with step 1
)
powershell -NoProfile -ExecutionPolicy Bypass -Command "$t = Get-ScheduledTask -TaskName 'SRTP Scale Agent' -ErrorAction SilentlyContinue; if ($t) { Write-Host ('   Service: installed, ' + $t.State) } else { Write-Host '   Service: not installed' }"
echo.
echo   1. Set up the config        (device key from the tracker)
echo   2. See which adapters are plugged in
echo   3. Test  - shows weights, saves nothing
echo   4. Install - runs at every boot, no window
echo   5. Check  - what is wrong?
echo   6. Open the setup notes
echo   7. Quit
echo.
set "choice="
set /p choice=
if "%choice%"=="1" goto config
if "%choice%"=="2" goto ports
if "%choice%"=="3" goto test
if "%choice%"=="4" goto install
if "%choice%"=="5" goto check
if "%choice%"=="6" goto notes
if "%choice%"=="7" exit /b
goto menu

:config
cls
echo.
if not exist "%~dp0scale-agent.config.json" (
  copy /y "%~dp0scale-agent.config.example.json" "%~dp0scale-agent.config.json" >nul
  echo   Created a config from the example.
) else (
  echo   Opening the existing config.
)
echo.
echo   Fill in deviceKey - that is the only thing you must change.
echo.
echo   Get it from the tracker:  Admin tab, "Floor scale device key", Create.
echo   It is shown once, so copy it before leaving that page.
echo.
echo   You do NOT need to list the scales. Every adapter is found
echo   automatically and you name it in the tracker afterwards.
echo.
echo   Save and close Notepad when you are done.
echo.
pause
notepad "%~dp0scale-agent.config.json"
goto menu

:ports
cls
echo.
echo   Adapters this computer can see:
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0scale-agent.ps1" -ListPorts
echo.
echo   You do not have to write these down - the agent finds them itself.
echo   This is here for when nothing shows up and you need to know why.
echo.
pause
goto menu

:test
if not exist "%~dp0scale-agent.config.json" (
  echo.
  echo   Do step 1 first.
  echo.
  pause
  goto menu
)
cls
echo.
echo   TEST - nothing is saved to the tracker.
echo.
echo   Put weight on a scale and take it off. You should see lines like
echo      POST (dry) A94RUT07A = 56 lb
echo.
echo   Press Ctrl+C when you have seen enough.
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0scale-agent.ps1" -DryRun
echo.
pause
goto menu

:install
if not exist "%~dp0scale-agent.config.json" (
  echo.
  echo   Do step 1 first.
  echo.
  pause
  goto menu
)
cls
net session >nul 2>&1
if errorlevel 1 (
  echo.
  echo   This step needs administrator rights. Windows will ask you to confirm.
  echo.
  powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~dp04-INSTALL-AS-SERVICE.cmd' -Verb RunAs"
  echo   Carry on in the window that opened.
  echo.
  pause
  goto menu
)
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0scale-agent.ps1" -Install
powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-ScheduledTask -TaskName 'SRTP Scale Agent'"
echo.
echo   Running, and it will start itself after a reboot.
echo.
echo   Now open the tracker: Admin tab, Floor scales. Each adapter appears
echo   there with a live weight. Lean on a scale, see which row moves, and
echo   pick its extruder.
echo.
pause
goto menu

:check
cls
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0scale-check.ps1"
pause
goto menu

:notes
notepad "%~dp0SETUP.txt"
goto menu
