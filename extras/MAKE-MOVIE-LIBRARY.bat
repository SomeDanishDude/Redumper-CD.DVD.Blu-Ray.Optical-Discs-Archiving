@echo off
setlocal
title Disc Archive - MAKE MOVIE LIBRARY
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if not exist "%PS%" set "PS=powershell.exe"
"%PS%" -NoProfile -NoLogo -ExecutionPolicy Bypass -File "%~dp0make-movie-library.ps1" %*
pause
