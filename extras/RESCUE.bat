@echo off
setlocal
title Disc Archive - RESCUE
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if not exist "%PS%" set "PS=powershell.exe"
"%PS%" -NoProfile -NoLogo -ExecutionPolicy Bypass -File "%~dp0..\disc-archive.ps1" -Mode Rescue %*
if errorlevel 1 pause
