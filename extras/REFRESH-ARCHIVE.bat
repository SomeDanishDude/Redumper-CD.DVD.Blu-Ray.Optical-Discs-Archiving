@echo off
setlocal
title Disc Archive - REFRESH EVERYTHING
rem One button to bring every view of the archive up to date:
rem   1. ANALYZE  - re-scan all dumps with the current analysis (+ manifests)
rem   2. INDEX    - rebuild the workbench index and _ARCHIVE-INDEX.csv
rem   3. MOVIES   - sync the Kodi movie library
rem All read-only against the dumps themselves - safe to run during a rip.
rem (VERIFY.bat, the full bit-rot check, stays separate: it reads every image
rem  end to end and deserves its own moment, not a spot in a quick refresh.)
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if not exist "%PS%" set "PS=powershell.exe"
echo.
echo  === 1/3  ANALYZE ===============================================
"%PS%" -NoProfile -NoLogo -ExecutionPolicy Bypass -File "%~dp0..\disc-archive.ps1" -Mode Analyze -NoPause
echo.
echo  === 2/3  INDEX =================================================
"%PS%" -NoProfile -NoLogo -ExecutionPolicy Bypass -File "%~dp0..\disc-archive.ps1" -Mode Index -NoPause
echo.
echo  === 3/3  MOVIE LIBRARY =========================================
"%PS%" -NoProfile -NoLogo -ExecutionPolicy Bypass -File "%~dp0make-movie-library.ps1"
echo.
echo  Refresh complete.
pause
