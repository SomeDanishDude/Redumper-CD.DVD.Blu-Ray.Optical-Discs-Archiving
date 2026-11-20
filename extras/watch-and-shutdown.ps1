# Watch the archive: when ripping is genuinely finished for the night, shut
# the PC down. ARM THIS ONLY WHEN THE LAST DISC OF THE NIGHT IS IN THE DRIVE.
#
# "Finished" is proven four ways at once before anything happens:
#   1. the active dump's _REPORT.txt is newer than EVERY .log under its
#      folder (_readback included) - the report is the pipeline's last word
#   2. redumper.exe is not running
#   3. no engine session is running in a non-Archive mode (Verify, Reverify,
#      Finish, Rescue, Iso, Analyze work WITHOUT redumper and must never be
#      powered off mid-task)
#   4. nothing in the archive has been written for $QuietMinutes
# Fallback: if NOTHING changes for $StuckMinutes (stuck or forgotten
# session, or the archive drive vanished), shut down anyway.
#
# The 3-minute countdown itself is guarded: if redumper starts again or any
# archive file changes during it, the shutdown is ABORTED automatically and
# the watch continues - a disc fed in at the last second is safe.
#
# Cancel: close this window / kill the powershell process, or run
#   shutdown /a
# during the countdown.
param(
    [string]$ArchiveRoot = '',
    [int]$QuietMinutes = 12,   # a slow disc swap must NOT read as "done"
    [int]$StuckMinutes = 90
)
$ErrorActionPreference = 'SilentlyContinue'
$logF = Join-Path $PSScriptRoot '_watchdog.txt'
function WLog([string]$m) {
    $line = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + '  ' + $m
    # UTF-8 like every other file in the toolset - the completion line quotes
    # dump names, and Danish letters must survive whoever reads this later.
    try { [IO.File]::AppendAllText($logF, $line + [Environment]::NewLine, (New-Object Text.UTF8Encoding($false))) } catch { }
    Write-Host $line
}

# same archive the engine uses, from the same settings file
if (-not $ArchiveRoot) {
    try {
        $cfg = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'archive-settings.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($cfg.OutRoot) { $ArchiveRoot = '' + $cfg.OutRoot }
    } catch { }
}
if (-not $ArchiveRoot) { $ArchiveRoot = 'Q:\DiscArchive' }

function Test-BusyMode {
    # non-Archive engine sessions run long read-only phases with redumper
    # idle and no file writes - the process list is the only honest signal
    $ps = Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue
    foreach ($p in $ps) {
        if ($p.CommandLine -match 'disc-archive\.ps1' -and
            $p.CommandLine -match '-Mode\s+(Verify|Reverify|Finish|Rescue|Iso|Analyze|Index)') { return $true }
    }
    return $false
}

WLog "watchdog armed - will SHUT DOWN the PC once ripping stops for $QuietMinutes minutes."
WLog "ARM THIS ONLY WHEN THE LAST DISC OF THE NIGHT IS IN THE DRIVE."
WLog "watching: $ArchiveRoot   (cancel: kill this process, or 'shutdown /a' in the countdown)"
$graceUntil = (Get-Date).AddMinutes(5)
$missingSince = $null

while ($true) {
    Start-Sleep -Seconds 30
    if (@(Get-Process redumper -ErrorAction SilentlyContinue).Count -gt 0) { continue }
    if ((Get-Date) -lt $graceUntil) { continue }
    if (Test-BusyMode) { continue }
    $done = $false

    if (-not (Test-Path -LiteralPath $ArchiveRoot)) {
        # the archive drive vanished: nothing can proceed - treat like stuck
        if (-not $missingSince) {
            $missingSince = Get-Date
            WLog "archive root $ArchiveRoot is unreachable - waiting for it to return."
        }
        if (((Get-Date) - $missingSince).TotalMinutes -lt $StuckMinutes) { continue }
        WLog ("archive root unreachable for {0:N0} minutes - shutting down." -f ((Get-Date) - $missingSince).TotalMinutes)
        $done = $true
    } else {
        $missingSince = $null
        $files = Get-ChildItem -LiteralPath $ArchiveRoot -Recurse -File -ErrorAction SilentlyContinue
        if (-not $files) { continue }
        $newest = $files | Sort-Object LastWriteTime -Descending | Select-Object -First 1
        $quietMin = ((Get-Date) - $newest.LastWriteTime).TotalMinutes
        if ($quietMin -lt $QuietMinutes) { continue }

        $lastLog = $files | Where-Object { $_.Extension -eq '.log' } |
                   Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($lastLog) {
            $folder = Split-Path $lastLog.FullName -Parent
            if ((Split-Path $folder -Leaf) -eq '_readback') { $folder = Split-Path $folder -Parent }
            $rep = Join-Path $folder '_REPORT.txt'
            # the report must beat EVERY log under this dump, _readback included
            # trailing backslash + ordinal compare: without them, a sibling dump
            # whose name merely EXTENDS this one ('...Del 1' vs '...Del 1 Extra')
            # gets its logs counted as this dump's and mistimes the verdict
            $newestLogHere = $files | Where-Object { $_.Extension -eq '.log' -and $_.FullName.StartsWith($folder + '\', [StringComparison]::OrdinalIgnoreCase) } |
                             Sort-Object LastWriteTime -Descending | Select-Object -First 1
            if ((Test-Path -LiteralPath $rep) -and $newestLogHere -and
                ((Get-Item -LiteralPath $rep).LastWriteTime -ge $newestLogHere.LastWriteTime)) {
                WLog ("'" + (Split-Path $folder -Leaf) + "' is COMPLETE: report newer than every log, redumper idle, archive quiet {0:N1} min." -f $quietMin)
                $done = $true
            }
        }
        if (-not $done -and $quietMin -ge $StuckMinutes) {
            WLog ("nothing has changed for {0:N0} minutes and redumper is not running - shutting down anyway." -f $quietMin)
            $done = $true
        }
    }

    if ($done) {
        WLog 'SHUTDOWN in 3 minutes. Run  shutdown /a  to cancel.'
        & "$env:SystemRoot\System32\shutdown.exe" /s /f /t 180 /c "Disc archive: ripping finished - PC shuts down in 3 minutes (shutdown /a cancels)"
        # guard the countdown: a disc fed in at the last second must not be
        # killed mid-write by the forced shutdown
        $countdownStart = Get-Date
        $aborted = $false
        while (((Get-Date) - $countdownStart).TotalSeconds -lt 170) {
            Start-Sleep -Seconds 10
            $busy = (@(Get-Process redumper -ErrorAction SilentlyContinue).Count -gt 0)
            if (-not $busy -and (Test-Path -LiteralPath $ArchiveRoot)) {
                $fresh = Get-ChildItem -LiteralPath $ArchiveRoot -Recurse -File -ErrorAction SilentlyContinue |
                         Where-Object { $_.LastWriteTime -gt $countdownStart } | Select-Object -First 1
                if ($fresh) { $busy = $true }
            }
            if ($busy) {
                & "$env:SystemRoot\System32\shutdown.exe" /a
                WLog 'countdown ABORTED - new disc activity detected; watching again.'
                $graceUntil = (Get-Date).AddMinutes(5)
                $aborted = $true
                break
            }
        }
        if (-not $aborted) { break }
    }
}
