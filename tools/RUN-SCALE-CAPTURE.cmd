@echo off
setlocal
title SRTP scale capture
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0run-capture.ps1"
