@echo off
setlocal
title Disc Archive - SHUTDOWN WHEN DONE
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if not exist "%PS%" set "PS=powershell.exe"
"%PS%" -NoProfile -NoLogo -ExecutionPolicy Bypass -File "%~dp0watch-and-shutdown.ps1" %*
pause
