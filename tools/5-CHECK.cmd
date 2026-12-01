@echo off
title SRTP scale agent - check
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0scale-check.ps1"
pause
