@echo off
title SRTP scale agent - list ports
echo.
echo   Looking for USB-to-serial adapters...
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0scale-agent.ps1" -ListPorts
echo.
echo   Write down the serial next to your scale's COM port.
echo   You will paste it into the config in the next step.
echo.
pause
