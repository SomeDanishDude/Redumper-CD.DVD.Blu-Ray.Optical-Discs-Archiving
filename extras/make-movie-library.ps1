# Build a clean movie library for Kodi out of the archive: one folder per
# VIDEO disc (DVD-Video / Blu-ray), containing a hardlink to the archived
# .iso. Hardlinks cost no disk space and need no admin rights - the library
# is just a second set of names for the same bytes, so game discs, logs and
# sidecar files never confuse the media player, and deleting the library
# never touches the archive.
#
# Safe to re-run any time (do so after ripping new discs): links are
# refreshed, movies whose dumps vanished are pruned - but pruning only ever
# runs when the archive is actually reachable and non-empty.
param(
    [string]$ArchiveRoot = '',
    [string]$LibraryRoot = 'Q:\MovieLibrary'
)
$ErrorActionPreference = 'Stop'

# same archive the engine uses, from the same settings file
if (-not $ArchiveRoot) {
    try {
        $cfg = Get-Content -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'archive-settings.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($cfg.OutRoot) { $ArchiveRoot = '' + $cfg.OutRoot }
    } catch { }
}
if (-not $ArchiveRoot) { $ArchiveRoot = 'Q:\DiscArchive' }

Write-Host ''
Write-Host "  archive : $ArchiveRoot"
Write-Host "  library : $LibraryRoot"
Write-Host ''

# ---- safety rails: never prune against a missing or colliding archive ----
if (-not (Test-Path -LiteralPath $ArchiveRoot)) {
    Write-Host "  archive root not found - nothing done, nothing pruned." -ForegroundColor Red
    exit 1
}
$aFull = [IO.Path]::GetFullPath($ArchiveRoot).TrimEnd('\') + '\'
$lFull = [IO.Path]::GetFullPath($LibraryRoot).TrimEnd('\') + '\'
if ($lFull.StartsWith($aFull, [StringComparison]::OrdinalIgnoreCase) -or
    $aFull.StartsWith($lFull, [StringComparison]::OrdinalIgnoreCase)) {
    Write-Host '  the library must live OUTSIDE the archive (and vice versa) - refusing.' -ForegroundColor Red
    exit 1
}
$dumps = @(Get-ChildItem -LiteralPath $ArchiveRoot -Directory -ErrorAction SilentlyContinue)
if ($dumps.Count -eq 0) {
    Write-Host '  the archive has no dump folders - nothing done, nothing pruned.' -ForegroundColor Red
    exit 1
}
New-Item -ItemType Directory -Path $LibraryRoot -Force | Out-Null

$made = 0; $skippedNonVideo = 0; $pruned = 0
$wanted = @{}

foreach ($d in $dumps) {
    if ($d.Name -like '_*') { continue }
    # the real image, never the CD convenience copy
    $isoFile = Get-ChildItem -LiteralPath $d.FullName -Filter '*.iso' -File -ErrorAction SilentlyContinue |
               Where-Object { $_.Name -notlike '* (mountable).iso' } | Select-Object -First 1
    if (-not $isoFile) { continue }

    # video disc? VIDEO_TS/BDMV in the manifest or report - and for Blu-rays,
    # the report's own 'media : BD' line: commercial BDs are UDF-only, so the
    # ISO9660 walker cannot list their files and the media line is the only
    # evidence the analyzer can leave.
    $isVideo = $false
    foreach ($probe in @('_CONTENTS.txt', '_REPORT.txt')) {
        $p = Join-Path $d.FullName $probe
        if (Test-Path -LiteralPath $p) {
            $ct = Get-Content -LiteralPath $p -Raw -Encoding UTF8
            if ($ct -match '(?i)VIDEO_TS|BDMV|DVD-Video') { $isVideo = $true; break }
            if ($probe -eq '_REPORT.txt' -and $ct -match '(?m)^\s*media\s*:\s*BD\b') { $isVideo = $true; break }
        }
    }
    if (-not $isVideo) { $skippedNonVideo++; continue }

    $dest = Join-Path $LibraryRoot $d.Name
    New-Item -ItemType Directory -Path $dest -Force | Out-Null
    $link = Join-Path $dest ($d.Name + '.iso')
    $strm = Join-Path $dest ($d.Name + '.strm')
    $wanted[$d.Name] = $true
    # always refresh: a re-ripped dump may be a new file, and recreating a
    # hardlink is free. Kodi's watched/resume state is keyed on the PATH,
    # which never changes, so nothing is lost. Paranoia: never delete the
    # link if it somehow IS the archive image itself.
    if ((Test-Path -LiteralPath $link) -and
        ([IO.Path]::GetFullPath($link) -ne [IO.Path]::GetFullPath($isoFile.FullName))) {
        Remove-Item -LiteralPath $link -Force
    }
    try {
        # WildcardPattern escape: bracketed disc names must never glob to a
        # DIFFERENT movie's file
        New-Item -ItemType HardLink -Path $link -Value ([WildcardPattern]::Escape($isoFile.FullName)) | Out-Null
        Remove-Item -LiteralPath $strm -Force -ErrorAction SilentlyContinue   # hardlink supersedes any old pointer
        Write-Host ("  [movie] " + $d.Name) -ForegroundColor Green
    } catch {
        # different volume or exotic FS: fall back to a .strm pointer file.
        # Kodi parses .strm content as UTF-8, so it must be WRITTEN as UTF-8 -
        # PS 5.1 Set-Content would write ANSI and a Danish title in the path
        # becomes an invalid byte sequence Kodi cannot open.
        [IO.File]::WriteAllText($strm, $isoFile.FullName, (New-Object Text.UTF8Encoding($false)))
        Remove-Item -LiteralPath $link -Force -ErrorAction SilentlyContinue
        Write-Host ("  [movie] " + $d.Name + '  (.strm pointer)') -ForegroundColor Green
    }
    $made++
}

# prune library folders whose dump no longer exists (archive verified above)
foreach ($lf in @(Get-ChildItem -LiteralPath $LibraryRoot -Directory -ErrorAction SilentlyContinue)) {
    if (-not $wanted.ContainsKey($lf.Name)) {
        Remove-Item -LiteralPath $lf.FullName -Recurse -Force
        Write-Host ("  [prune] " + $lf.Name) -ForegroundColor Yellow
        $pruned++
    }
}

Write-Host ''
Write-Host ("  movies linked: $made    non-video dumps skipped: $skippedNonVideo    pruned: $pruned") -ForegroundColor Cyan
Write-Host ''
Write-Host '  Point Kodi at this folder as a Movies source and it does the rest.'
