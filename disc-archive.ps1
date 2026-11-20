#requires -version 5.1
<#
================================================================================
 disc-archive.ps1  --  zero-configuration optical disc archiver (redumper front)
================================================================================
 You should never need to edit this file.

 It finds redumper.exe, finds your optical drive, finds the best place to store
 the archive, works out whether the disc is a CD / DVD / Blu-ray, suggests a
 name from the disc label, dumps it, keeps re-reading the damaged sectors until
 they stop improving, then splits + hashes + indexes the result.

 Modes (pick one with the .bat launchers, or -Mode on the command line):
   Archive  - the main loop. Insert disc, confirm name, walk away.
   Rescue   - hammer an already-dumped disc, ideally in a DIFFERENT drive.
   Verify   - re-hash the archive and compare against the stored .dat files.
   Index    - rebuild _ARCHIVE-INDEX.csv from what is on disk.
   Finish   - split/hash/re-report an existing dump from disk, no disc needed.
   Reverify - read the disc a second time and compare with the archive.
   Iso      - make the double-clickable .iso from a data CD's BIN/CUE.
   Analyze  - re-run the disc analysis over existing dumps, no disc needed.
================================================================================
#>

[CmdletBinding()]
param(
    [ValidateSet('Archive', 'Rescue', 'Verify', 'Index', 'Finish', 'Reverify', 'Iso', 'Analyze')]
    [string]$Mode = 'Archive',

    # All optional - everything below is auto-detected when omitted.
    [string]$Drive,
    [string]$OutRoot,
    [string]$Name,
    [ValidateSet('CD', 'DVD', 'BD', 'AUTO')]
    [string]$Type = 'AUTO',
    [switch]$NoEject,
    [switch]$AutoDetectDrive,   # pass redumper --auto-detect (generic drives)
    [switch]$ForceRefine,       # pass redumper --force-refine (skip TOC check)
    [switch]$LbaEndBySubcode,   # for protected game CDs that report a fake, huge TOC
    [switch]$Once,              # do one disc and exit instead of looping
    [switch]$Overwrite,         # redump from scratch without asking, even if a dump exists
    [switch]$NoReadBack,        # skip the second physical read (halves the time per disc)
    [switch]$NoIso,             # do not write the convenience .iso
    [int]$Speed = 0,            # override the pass-0 read speed (0 = use the default)
    [switch]$NoAutoSpeed,       # do not drop the speed automatically when errors spike
    [switch]$Fragile,           # CRACKED or delaminating disc: minimum RPM everywhere,
                                # one read only - a cracked disc can shatter at speed
    [switch]$NoPause            # skip the press-any-key pauses (for chained runs)
)

$ErrorActionPreference = 'Stop'

# ------------------------------------------------------------------ tunables --
# Sane defaults. Only touch if you know why.
$Tune = @{
    DumpRetries        = 4     # pass 0 maps the damage fast
    RefineBudgetMin    = 60    # hard ceiling on refining per disc
    RefineMaxPasses    = 3
    RefineFirstRetries = 2     # first pass is a calibration pass: it measures the disc
    RefineMaxRetries   = 1000
    RescueBudgetMin    = 240
    RescueMaxPasses    = 4
    RescueFirstRetries = 4
    RescueMaxRetries   = 2000
    NoGainPassesStop   = 2     # stop after N passes that recover nothing

    # --- the automatic pipeline. All of this happens on its own after a rip. ---
    AlwaysMakeIso      = $true   # also write a double-clickable .iso for data CDs
    VerifyHashesAfter  = $true   # re-hash what was written and compare with the .dat
    ReadBackVerify     = $true   # read the disc a SECOND time and compare (doubles
                                 # the time per disc - set to $false to turn off)
    RebuildIndexAtEnd  = $true   # tidy the archive index when the session ends

    # --- drop the read speed automatically if a disc starts erroring badly ---
    AutoSlowOnErrors   = $true
    SpeedWatchMinSec   = 70000   # judge nothing until this many sectors are read
                                 # (the raw dump opens with ~45000 lead-in sectors)
    SpeedWatchDensity  = 2.0     # % of sectors with C2 errors that counts as "bad"
    SpeedWatchSpread   = 30.0    # ...and they must be spread over this % of the read,
                                 # so a copy-protection ring or one scuff never triggers it
    SpeedFloor         = 4       # never drop below this
    SpeedMaxDownshifts = 2
    # Dump speed: an explicit request at a REALISTIC maximum. Two lessons
    # bought with real discs on the BU40N: (1) no request at all ("optimal")
    # lets cautious firmware crawl on raw CD reads, and (2) a huge overshoot
    # (48x on a 24x drive) makes the firmware THRASH - seek-per-sector,
    # audible head hunting, ~1 sector/second. So request what hardware of
    # this class genuinely does: slim drives top out near CD 24x / DVD 8x /
    # BD 6x. CD 24 is the current default (the drive's rated maximum); drop
    # it back to 16 if a drive proves unstable at 24. The refine passes still
    # run slow, where slow actually helps. Drop is the fallback ladder when
    # the error-rate watch decides the disc cannot take the speed - NOTE the
    # watch currently works on CD reads only (it measures the .scram); DVD/BD
    # dumps run at their requested speed without an automatic fallback.
    Speeds             = @{
        CD      = @{ Dump = 24; Refine = @(4, 2, 1); Drop = @(12, 6) }
        DVD     = @{ Dump = 8;  Refine = @(2, 1, 1); Drop = @(4, 2) }
        BD      = @{ Dump = 6;  Refine = @(2, 2, 1); Drop = @(4, 2) }
        UNKNOWN = @{ Dump = 0;  Refine = @(0, 0, 0); Drop = @(4, 2) }   # 0 = let redumper decide
    }
    MinFreeGB          = @{ CD = 2; DVD = 12; BD = 60; UNKNOWN = 12 }

    # --- console display. Filtering affects the SCREEN only - the .log on
    #     disk always keeps every line redumper produces. ---
    ConsoleQuiet       = $true   # filter repeated redumper chatter on screen
    ConsoleShowOnce    = @(      # regexes: show the first match, drop repeats
        'drive not found in the database'
        'not found in the database'
        'using generic drive'
        '^redumper v\d'
        '^redumper \(build'
        '^arguments: '           # duplicates the $ redumper line we already print
        '^drive information$'    # the identical per-command drive header block
        '^path: '
        '^inquiry: '
        '^configuration: '
        '^profile: '
        '^read speed: '
        '^image path: '
        '^image name: '
    )
    ConsoleRepeatMax   = 8       # identical-looking lines shown before collapsing
    # Lines with no human value on screen (the .log keeps every one of them).
    # This list was built by MINING the archive's own .log files for what
    # redumper actually prints, not by guessing.
    ConsoleDrop        = @(
        '^REDUMP\.INFO errors'                # redump.org submission bookkeeping
        '^\*\*\* [A-Z]+ \(time check'         # redumper phase markers - the script prints its own
        '^=== \d{4}-\d\d-\d\d '               # log session separator banners
        '^0[0-9A-Fa-f]{3} : '                 # raw hex-dump rows (PVD contents etc.)
        '^MSF: .*Q-Data:'                     # subchannel hexdump flood (offset-shift analysis)
        '^LBA:\s+-?\d+(\s*->\s*-?\d+)?,\s*(MSF|offset)'  # offset-shift relocation tables
    )
    # Plain-language one-liners printed under known redumper messages, once per
    # disc, so nobody needs a README to know whether to worry.
    ConsoleNotes       = @(
        @{ Pattern = '^generated sectors \(0x55\)'
           Note    = 'sectors never read get placeholder bytes and are tracked in the .state map' }
        @{ Pattern = 'lead-out ends with unavailable sector'
           Note    = 'the last sector before the lead-out is unreachable on most drives - normal' }
        @{ Pattern = 'incomplete pre-gap'
           Note    = 'the pre-gap sits BEFORE the disc officially starts - reading most of it is a bonus' }
        @{ Pattern = 'TOC / QTOC mismatch'
           Note    = 'disc structure quirk (mastering sloppiness), recorded in the log - not data loss' }
        @{ Pattern = 'skipping Universal Hash|non-zero data range is not continuous'
           Note    = 'redump.org bookkeeping only - your own hashes are unaffected' }
        @{ Pattern = 'unscrambled sector read'
           Note    = 'protection-region weirdness, handled automatically' }
        @{ Pattern = 'data errors detected, unable to continue'
           Note    = 'the clean-split check refusing, as it should while sectors are unrecovered - the forced split follows automatically' }
        @{ Pattern = 'subcode desync'
           Note    = 'subchannel wobble - does not touch the data; the raw subchannel is archived anyway' }
        @{ Pattern = 'lead-in starts with unavailable sector'
           Note    = 'the first lead-in sectors are out of reach for this class of drive - normal, not damage' }
        @{ Pattern = 'descramble failed'
           Note    = 'a stretch that would not decode into sectors - it becomes the "no structure" region in the analysis; protected discs do this on purpose' }
        @{ Pattern = '^invalid sync sectors:'
           Note    = 'the same no-structure sectors, listed - the verdict and files-hit sections decide whether they matter' }
        @{ Pattern = '^errors detected, track:'
           Note    = 'the per-track damage summary the script reads: SKIP = never read, C2 = suspect samples - the verdict weighs these' }
        @{ Pattern = 'offset shift detected'
           Note    = 'this disc shifts its write offset partway through (StarForce-style mastering) - the script re-splits with the correction automatically' }
        @{ Pattern = '^offset shift correction applied'
           Note    = 'the shifting offsets are compensated - the image decodes correctly' }
    )
    DisableQuickEdit   = $true   # stop one stray click from freezing the console

    # --- known drive profiles ---------------------------------------------
    # redumper matches drives by name AND firmware revision; a newer firmware
    # (this BU40N reports 1.05, the database entry is 1.00) misses the entry
    # and falls back to GENERIC - losing the drive's real abilities. The key
    # is matched against the Windows drive caption; the args replicate the
    # redumper database entry for that mechanism. GENERIC lost two things on
    # the BU40N: pre-gap reading down to LBA -135 (recovers the "COMPLETE
    # except LBA 0" discs) and MediaTek cache lead-out extraction (MTK8B).
    # If redumper ever complains about a failed drive/cache test with this
    # applied, delete the entry and it reverts to the generic fallback.
    DriveProfiles      = @{
        'BU40N' = @('--drive-type=MTK8B', '--drive-read-offset=6', '--drive-c2-shift=0',
                    '--drive-pregap-start=-135', '--drive-read-method=BE',
                    '--drive-sector-order=DATA_C2_SUB')
    }
}

if ($NoReadBack) { $Tune.ReadBackVerify = $false }
if ($NoIso)      { $Tune.AlwaysMakeIso  = $false }
if ($NoAutoSpeed) { $Tune.AutoSlowOnErrors = $false }
if ($Speed -gt 0) {
    foreach ($k in @($Tune.Speeds.Keys)) { $Tune.Speeds[$k].Dump = $Speed }
}
if ($Fragile) {
    # A cracked disc can shatter at high RPM - the one failure with no recovery
    # of any kind. Everything runs at the minimum speed, there is exactly ONE
    # full read (no read-back), and no speed experiments of any sort.
    foreach ($k in @($Tune.Speeds.Keys)) {
        $Tune.Speeds[$k].Dump   = 1
        $Tune.Speeds[$k].Refine = @(1, 1, 1)
        $Tune.Speeds[$k].Drop   = @(1, 1)
    }
    $Tune.AutoSlowOnErrors = $false
    $Tune.ReadBackVerify   = $false
}

$script:Rd = $null
$script:Build = 'redumper'
$script:Cfg = $null
$script:CfgPath = Join-Path $PSScriptRoot 'archive-settings.json'
$script:DriveArgs = @()       # per-drive redumper overrides (see Tune.DriveProfiles)
$script:RdShownOnce = @{}     # show-once console patterns already printed
$script:RdOnceNoteShown = $false  # the "shown once" explainer, printed one time
$script:RdSupCount = @{}      # per-command repeat counts for the collapse filter
$script:RdLastBlank = $false
# Live tally of SCSI errors as they scroll past - counted from the console
# stream, so it sees every error even when the display suppresses repeats and
# regardless of when redumper flushes its own log. Reset per disc.
$script:ScsiTally = [pscustomobject]@{ Total = 0; Medium = 0; Hardware = 0; Other = 0 }
$script:RdErrNoteShown = $false   # the once-per-disc "red is the map" note
$script:RdNoteShown = @{}         # per-disc translation notes already printed
$script:RdSectorCount = [long]0   # this disc's sector count, for the ECC/EDC translator
$script:ConsoleMode0 = 0      # original console mode, restored on exit

# ================================================================== console ==
# Keep the viewport glued to the newest output: if the user has scrolled up,
# pull the window back down so live progress is always on screen. The classic
# console honours this; terminals that do not support it simply ignore it.
function Sync-ConsoleScroll {
    try {
        $r = $host.UI.RawUI
        $top = $r.CursorPosition.Y - $r.WindowSize.Height + 1
        if ($top -lt 0) { $top = 0 }
        if ($r.WindowPosition.Y -ne $top) {
            $pos = $r.WindowPosition
            $pos.X = 0
            $pos.Y = $top
            $r.WindowPosition = $pos
        }
    } catch { }
}

function Write-Rule { param([string]$Color = 'DarkGray')
    Write-Host ('  ' + ('-' * 74)) -ForegroundColor $Color
    Sync-ConsoleScroll
}
function Write-Head { param([string]$Text, [string]$Color = 'Cyan')
    Write-Host ''
    Write-Host ('  ' + ('=' * 74)) -ForegroundColor $Color
    Write-Host ('   ' + $Text) -ForegroundColor $Color
    Write-Host ('  ' + ('=' * 74)) -ForegroundColor $Color
    Sync-ConsoleScroll
}
function Write-Step { param([string]$Text) Write-Host ''; Write-Host ("  >> $Text") -ForegroundColor White; Sync-ConsoleScroll }
function Write-Ok   { param([string]$Text) Write-Host ("  [ok]   $Text") -ForegroundColor Green; Sync-ConsoleScroll }
function Write-Info { param([string]$Text) Write-Host ("  [info] $Text") -ForegroundColor Gray; Sync-ConsoleScroll }
function Write-Warn2{ param([string]$Text) Write-Host ("  [warn] $Text") -ForegroundColor Yellow; Sync-ConsoleScroll }
function Write-Err2 { param([string]$Text) Write-Host ("  [FAIL] $Text") -ForegroundColor Red; Sync-ConsoleScroll }

function Read-Choice {
    param([string]$Prompt, [string]$Keys, [string]$Default = '')
    while ($true) {
        Write-Host ("  $Prompt ") -NoNewline -ForegroundColor White
        $k = $null
        try { $k = [Console]::ReadKey($true) } catch { }
        if ($null -eq $k) {
            $line = Read-Host
            if (-not $line -and $Default) { Write-Host $Default; return $Default }
            if ($line -and $Keys.ToUpper().Contains($line.Substring(0, 1).ToUpper())) {
                return $line.Substring(0, 1).ToUpper()
            }
            Write-Host ''
            continue
        }
        if ($k.Key -eq 'Enter' -and $Default) { Write-Host $Default; return $Default }
        $c = ([string]$k.KeyChar).ToUpper()
        if ($Keys.ToUpper().Contains($c) -and $c.Trim()) { Write-Host $c; return $c }
        Write-Host ''
    }
}

function Pause-Here { param([string]$Text = 'Press any key to continue . . .')
    if ($NoPause) { return }
    Write-Host ''
    Write-Host "  $Text" -ForegroundColor DarkGray
    try { [void][Console]::ReadKey($true) } catch { Read-Host | Out-Null }
}

# ================================================================ discovery ==
function Find-Redumper {
    $local = Join-Path $PSScriptRoot 'redumper.exe'
    if (Test-Path -LiteralPath $local) { return $local }
    $cmd = Get-Command 'redumper.exe' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

function Get-OpticalDrives {
    $list = @()
    try {
        foreach ($d in @(Get-CimInstance Win32_CDROMDrive -ErrorAction Stop)) {
            if (-not $d.Drive) { continue }
            $list += [pscustomobject]@{
                Letter      = $d.Drive.TrimEnd('\')
                Caption     = (('' + $d.Caption).Trim())
                MediaLoaded = [bool]$d.MediaLoaded
            }
        }
    } catch { }
    return $list
}

function Test-DiscPresent {
    param([string]$Letter)
    try {
        $d = Get-CimInstance Win32_CDROMDrive -ErrorAction Stop |
             Where-Object { $_.Drive -and $_.Drive.TrimEnd('\') -eq $Letter }
        if ($d) { return [bool]$d.MediaLoaded }
    } catch { }
    return $false
}

function Resolve-OpticalDrive {
    param([string]$Preferred)
    $drives = @(Get-OpticalDrives)
    if (-not $drives -or $drives.Count -eq 0) { return $null }

    if ($Preferred) {
        $p = $Preferred.TrimEnd('\')
        if ($p.Length -eq 1) { $p = $p + ':' }
        $hit = $drives | Where-Object { $_.Letter -eq $p }
        if ($hit) { return @($hit)[0] }
        Write-Warn2 "Drive $p is not an optical drive on this system - auto-detecting instead."
    }

    if ($drives.Count -eq 1) { return $drives[0] }

    $loaded = @($drives | Where-Object { $_.MediaLoaded })
    if ($loaded.Count -eq 1) { return $loaded[0] }

    # The drive remembered from last session is only ever the DEFAULT keystroke
    # in the picker, never an override - a drive that has a disc in it still
    # wins outright above, and a stale letter simply does not match.
    $last = ''
    try { if ($script:Cfg -and $script:Cfg.LastDrive) { $last = '' + $script:Cfg.LastDrive } } catch { }
    $def = '1'
    Write-Step 'More than one optical drive found - pick one:'
    for ($i = 0; $i -lt $drives.Count; $i++) {
        $tag = '(empty)'
        if ($drives[$i].MediaLoaded) { $tag = '(disc inserted)' }
        if ($last -and $drives[$i].Letter -eq $last -and $i -lt 9 -and
            ($loaded.Count -eq 0 -or $drives[$i].MediaLoaded)) { $def = [string]($i + 1) }
        Write-Host ("     [{0}] {1}  {2}  {3}" -f ($i + 1), $drives[$i].Letter, $drives[$i].Caption, $tag)
    }
    $keys = -join (1..([Math]::Min($drives.Count, 9)))
    $c = Read-Choice -Prompt "Drive [1-$($drives.Count)]:" -Keys $keys -Default $def
    return $drives[([int]$c) - 1]
}

# Pick the drive-specific redumper overrides for the resolved drive, if we
# know its mechanism (see the DriveProfiles comment in the tunables).
function Set-DriveArgs {
    param($DriveObj)
    $script:DriveArgs = @()
    if (-not $DriveObj) { return }
    foreach ($k in @($Tune.DriveProfiles.Keys)) {
        if ($DriveObj.Caption -match $k) {
            $script:DriveArgs = @($Tune.DriveProfiles[$k])
            Write-Info ("drive profile: known mechanism ($k) - applying its database configuration")
            Write-Info '               (pre-gap and lead-out reading work even though redumper does'
            Write-Info '               not recognise this exact firmware revision)'
            break
        }
    }
}

# IMAPI first (authoritative), then volume size, then give up gracefully.
function Get-MediaKind {
    param([string]$Letter)

    try {
        $dm = New-Object -ComObject IMAPI2.MsftDiscMaster2
        foreach ($id in $dm) {
            $rec = New-Object -ComObject IMAPI2.MsftDiscRecorder2
            $rec.InitializeDiscRecorder($id)
            $vols = @($rec.VolumePathNames) | ForEach-Object { ('' + $_).TrimEnd('\') }
            if ($vols -notcontains $Letter) { continue }
            $fmt = New-Object -ComObject IMAPI2.MsftDiscFormat2Data
            $fmt.Recorder = $rec
            $t = 0
            try { $t = [int]$fmt.CurrentPhysicalMediaType } catch { $t = 0 }
            if ($t -ge 1 -and $t -le 3)   { return 'CD' }
            if ($t -ge 4 -and $t -le 13)  { return 'DVD' }
            if ($t -ge 14 -and $t -le 16) { return 'DVD' }   # HD DVD - treated as ISO family
            if ($t -ge 17 -and $t -le 19) { return 'BD' }
        }
    } catch { }

    # Fallback: how big is the mounted volume?
    try {
        $ld = Get-CimInstance Win32_LogicalDisk -Filter ("DeviceID='" + $Letter + "'") -ErrorAction Stop
        if ($ld -and $ld.Size -gt 0) {
            $gb = $ld.Size / 1GB
            if ($gb -lt 0.95) { return 'CD' }
            if ($gb -lt 9.5)  { return 'DVD' }
            return 'BD'
        }
    } catch { }

    return 'UNKNOWN'
}

function Get-DiscLabel {
    param([string]$Letter)
    try {
        $ld = Get-CimInstance Win32_LogicalDisk -Filter ("DeviceID='" + $Letter + "'") -ErrorAction Stop
        if ($ld -and $ld.VolumeName) { return ('' + $ld.VolumeName).Trim() }
    } catch { }
    return ''
}

function Wait-ForDisc {
    param([string]$Letter)
    if (Test-DiscPresent $Letter) { return $true }
    Write-Host ''
    Write-Host "  Insert a disc into $Letter ...  " -NoNewline -ForegroundColor Yellow
    Write-Host '(or press Q to quit)' -ForegroundColor DarkGray
    $spin = '|/-\'
    $i = 0
    while ($true) {
        # A WMI query is not free - poll the drive every 4th spin (~2.4 s) and
        # keep only the keyboard check at the 600 ms cadence.
        if (($i % 4) -eq 0 -and (Test-DiscPresent $Letter)) { break }
        try {
            if ([Console]::KeyAvailable) {
                $k = [Console]::ReadKey($true)
                if ($k.Key -eq 'Escape' -or ([string]$k.KeyChar).ToUpper() -eq 'Q') {
                    Write-Host "`r  cancelled.                    "
                    return $false
                }
            }
        } catch { }
        Write-Host ("`r  waiting " + $spin[$i % 4] + ' ') -NoNewline -ForegroundColor DarkGray
        $i++
        Start-Sleep -Milliseconds 600
    }
    Write-Host "`r  disc detected.               " -ForegroundColor Green
    # Give the drive a moment to finish spinning up / mounting the volume.
    Start-Sleep -Seconds 3
    return $true
}

# =================================================================== config ==
function Get-BestOutRoot {
    $fixed = @()
    try {
        $fixed = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop)
    } catch { }
    if (-not $fixed -or $fixed.Count -eq 0) { return (Join-Path $env:USERPROFILE 'DiscArchive') }

    # 1. Reuse an archive folder that already exists (continuity beats free space).
    $existing = @()
    foreach ($d in $fixed) {
        $p = Join-Path $d.DeviceID '\DiscArchive'
        if (Test-Path -LiteralPath $p) {
            $existing += [pscustomobject]@{ Path = $p; Free = [long]$d.FreeSpace }
        }
    }
    if ($existing.Count -gt 0) {
        return (@($existing | Sort-Object Free -Descending)[0]).Path
    }

    # 2. Otherwise the non-system fixed drive with the most free space.
    $sys = ('' + $env:SystemDrive).TrimEnd('\')
    $cand = @($fixed | Where-Object { $_.DeviceID -ne $sys } | Sort-Object FreeSpace -Descending)
    if ($cand.Count -eq 0) { $cand = @($fixed | Sort-Object FreeSpace -Descending) }
    return (Join-Path $cand[0].DeviceID '\DiscArchive')
}

function Load-Config {
    $cfg = @{ OutRoot = ''; LastDrive = '' }
    if (Test-Path -LiteralPath $script:CfgPath) {
        try {
            $j = Get-Content -LiteralPath $script:CfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($j.OutRoot)   { $cfg.OutRoot = '' + $j.OutRoot }
            if ($j.LastDrive) { $cfg.LastDrive = '' + $j.LastDrive }
        } catch { }
    }
    return $cfg
}

function Save-Config {
    param($Cfg)
    try {
        Write-Utf8 -Path $script:CfgPath -Text (([pscustomobject]$Cfg) | ConvertTo-Json)
    } catch { }
}

function Get-FreeGB {
    param([string]$Path)
    try {
        $root = ([System.IO.Path]::GetPathRoot($Path)).TrimEnd('\')
        $d = Get-CimInstance Win32_LogicalDisk -Filter ("DeviceID='" + $root + "'") -ErrorAction Stop
        if ($d) { return [math]::Round($d.FreeSpace / 1GB, 1) }
    } catch { }
    return -1
}

# ==================================================================== names ==
function New-SafeName {
    param([string]$Text)
    if (-not $Text) { return '' }
    $s = $Text.Trim()
    foreach ($c in [System.IO.Path]::GetInvalidFileNameChars()) { $s = $s.Replace([string]$c, '-') }
    $s = $s -replace '\s+', ' '
    $s = $s.Trim([char[]]@(' ', '.', '-', '_'))
    if ($s.Length -gt 120) { $s = $s.Substring(0, 120).Trim() }
    return $s
}

# Turn PIXELINE_7 / FULDAFFIS into something a human wants to read.
function Format-LabelGuess {
    param([string]$Label)
    if (-not $Label) { return '' }
    $s = $Label -replace '[_]+', ' '
    $s = $s -replace '\s+', ' '
    $s = $s.Trim()
    if ($s -cmatch '^[A-Z0-9 \-\.]+$' -and $s -match '[A-Z]{3}') {
        $ti = (Get-Culture).TextInfo
        $s = $ti.ToTitleCase($s.ToLower())
        foreach ($a in @('CD','DVD','BD','ROM','PC','TV','HD','UK','US','II','III','IV','VI','VII','VIII','IX','XP','3D')) {
            $s = $s -replace ('(?<![A-Za-z0-9])' + $a + '(?![A-Za-z0-9])'), $a
        }
    }
    return (New-SafeName $s)
}

# ============================================================ redumper glue ==
function Write-Utf8 {
    param([string]$Path, [string]$Text)
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Text, $enc)
}

# -------------------------------------------------- resize-proof status line --
# One-line \r status writer that survives dragging/resizing the window mid-rip.
# The old approach measured the console ONCE and padded every redraw to that
# full width - shrink the window and every padded line wraps onto a second row,
# the \r only returns to the start of the WRAPPED row, and each redraw leaves
# another stale fragment: a staircase of garbage. This one measures the console
# at EVERY write, trims the text so it can never wrap, and pads only enough to
# erase what the PREVIOUS write left behind.
$script:StatusLen = 0
function Write-StatusLine {
    param([string]$Text)
    $w = 100
    try { $w = $host.UI.RawUI.WindowSize.Width } catch { }
    if ($w -lt 24) { $w = 24 }
    $max = $w - 1
    if ($Text.Length -gt $max) { $Text = $Text.Substring(0, $max) }
    $pad = $script:StatusLen - $Text.Length
    if ($pad -lt 0) { $pad = 0 }
    if (($Text.Length + $pad) -gt $max) { $pad = $max - $Text.Length }
    Write-Host ("`r" + $Text + (' ' * $pad)) -NoNewline
    $script:StatusLen = $Text.Length
}
function Clear-StatusLine {
    $w = 100
    try { $w = $host.UI.RawUI.WindowSize.Width } catch { }
    $n = [Math]::Min($script:StatusLen, $w - 1)
    if ($n -lt 0) { $n = 0 }
    Write-Host ("`r" + (' ' * $n) + "`r") -NoNewline
    $script:StatusLen = 0
}

function Get-LogSince {
    param([string]$Path, [long]$Offset)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return '' }
    try {
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open,
                                     [System.IO.FileAccess]::Read,
                                     [System.IO.FileShare]::ReadWrite)
        try {
            if ($Offset -lt 0 -or $Offset -gt $fs.Length) { $Offset = 0 }
            [void]$fs.Seek($Offset, [System.IO.SeekOrigin]::Begin)
            $ms = New-Object System.IO.MemoryStream
            $fs.CopyTo($ms)
            $bytes = $ms.ToArray()
            # redumper writes its log in UTF-8 (byte-verified: Danish aa-ring
            # is C3 A5 on disk), so the strict UTF-8 decode is the CORRECT
            # path, not just an optimistic first try. The ANSI fallback only
            # exists for a hand-edited or foreign log that is not valid UTF-8.
            try {
                $strict = New-Object System.Text.UTF8Encoding($false, $true)
                return $strict.GetString($bytes)
            } catch {
                return [System.Text.Encoding]::Default.GetString($bytes)
            }
        } finally { $fs.Dispose() }
    } catch { return '' }
}

# Run redumper with its output CAPTURED so this script - not the child - owns
# the console. That is what makes the noise filter and the pinned auto-scroll
# possible: every line passes through Show-RdLine, carriage-return progress
# updates redraw one line instead of piling up, and the viewport follows the
# newest output. Everything redumper prints still lands in its own .log file,
# so nothing is lost - this shapes the screen only. If the runner cannot be
# compiled, the old direct-to-console behaviour is the fallback.
$script:RdRunnerReady = $null
function Initialize-RdRunner {
    if ($null -ne $script:RdRunnerReady) { return $script:RdRunnerReady }
    $script:RdRunnerReady = $false
    try {
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

// Runs a child with stdout/stderr captured. Two background threads pump the
// pipes into a queue - a redirected child BLOCKS the moment a pipe buffer
// fills, so the pipes must always be drained no matter what the UI is doing.
public class RdRun
{
    Process p;
    ConcurrentQueue<string> q = new ConcurrentQueue<string>();
    int open;

    public static RdRun Start(string exe, string args)
    {
        RdRun r = new RdRun();
        ProcessStartInfo si = new ProcessStartInfo(exe, args);
        si.UseShellExecute = false;
        si.RedirectStandardOutput = true;
        si.RedirectStandardError = true;
        // redumper emits UTF-8 - byte-verified against its own .log/.dat files
        // (Danish aa-ring = C3 A5). Decoding it as ANSI is what turned every
        // "aa-ring" into the two-character "A-tilde yen" garble on screen.
        // UTF8Encoding replaces (never throws on) invalid bytes, so a legacy
        // ANSI byte from some odd disc label degrades to one odd glyph
        // instead of killing the pump thread.
        si.StandardOutputEncoding = new UTF8Encoding(false);
        si.StandardErrorEncoding = new UTF8Encoding(false);
        r.p = new Process();
        r.p.StartInfo = si;
        r.p.Start();
        r.open = 2;
        Thread a = new Thread(delegate() { r.Pump(r.p.StandardOutput); });
        Thread b = new Thread(delegate() { r.Pump(r.p.StandardError); });
        a.IsBackground = true; b.IsBackground = true;
        a.Start(); b.Start();
        return r;
    }

    void Pump(System.IO.StreamReader sr)
    {
        try {
            char[] buf = new char[4096];
            int n;
            while ((n = sr.Read(buf, 0, buf.Length)) > 0) q.Enqueue(new string(buf, 0, n));
        } catch { }
        Interlocked.Decrement(ref open);
    }

    public string ReadChunk(int timeoutMs)
    {
        StringBuilder sb = new StringBuilder();
        string s;
        int start = Environment.TickCount;
        while (true) {
            while (q.TryDequeue(out s)) sb.Append(s);
            if (sb.Length > 0) return sb.ToString();
            if (Done()) return "";
            if ((Environment.TickCount - start) >= timeoutMs) return "";
            Thread.Sleep(25);
        }
    }

    public bool Done() { return p.HasExited && Thread.VolatileRead(ref open) <= 0 && q.IsEmpty; }
    public int ExitCode { get { try { return p.ExitCode; } catch { return -1; } } }
    public void Kill() { try { p.Kill(); } catch { } }
    public void WaitExit() { try { p.WaitForExit(); } catch { } }
}

// QuickEdit: one stray click puts the classic console into selection mode and
// FREEZES all output until a key is pressed - fatal to an overnight rip.
public static class ConsoleUtil
{
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr GetStdHandle(int n);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetConsoleMode(IntPtr h, out uint m);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetConsoleMode(IntPtr h, uint m);

    public static uint DisableQuickEdit()
    {
        IntPtr h = GetStdHandle(-10);
        uint m;
        if (!GetConsoleMode(h, out m)) return 0;
        SetConsoleMode(h, (m | 0x80u) & ~0x40u);
        return m;
    }
    public static void RestoreMode(uint m)
    {
        if (m == 0) return;
        IntPtr h = GetStdHandle(-10);
        SetConsoleMode(h, m);
    }
}
'@
        $script:RdRunnerReady = $true
    } catch { $script:RdRunnerReady = $false }
    return $script:RdRunnerReady
}

# Decide what one redumper console line looks like on screen. DISPLAY ONLY -
# the .log on disk keeps every line regardless of what gets filtered here.
function Show-RdLine {
    param([string]$Line)
    $t = $Line.TrimEnd()
    if (-not $t.Trim()) {
        if ($script:RdLastBlank) { return }
        $script:RdLastBlank = $true
        Write-Host ''
        return
    }
    $script:RdLastBlank = $false
    $tt = $t.Trim()

    # Remember the disc's sector count: it lets the ECC/EDC translator below
    # tell "the unreachable final sector" apart from real mid-disc damage.
    if ($tt -match '^sectors count(?: \([A-Z0-9_]+\))?: (\d+)') { $script:RdSectorCount = [long]$Matches[1] }

    if (-not $script:RdErrNoteShown -and $tt -match '(?i)\b(C2 error|SCSI error)\b') {
        # Shown once per disc, ahead of the first red line: the red is the
        # damage MAP being drawn, not the verdict on the dump.
        $script:RdErrNoteShown = $true
        Write-Host '     (red lines during a read are the damage MAP being drawn - the refine' -ForegroundColor DarkGray
        Write-Host '      passes re-read all of it, and the final verdict + checksum verification' -ForegroundColor DarkGray
        Write-Host '      decide what actually matters. Judge the disc by its report, not the red.)' -ForegroundColor DarkGray
    }

    if ($tt -match '(?i)SCSI error \(SC:\s*([^,)]+)(?:,\s*SK:\s*([^,)]+))?') {
        # Not every status carries a sense key (BUSY, RESERVATION CONFLICT) -
        # those are drive-side trouble too, and must not vanish from the tally.
        $script:ScsiTally.Total++
        $sc = $Matches[1].Trim().ToUpper()
        $sk = ''
        if ($Matches[2]) { $sk = $Matches[2].Trim().ToUpper() }
        if ($sk -like '*MEDIUM*') { $script:ScsiTally.Medium++ }
        elseif ($sk -like '*HARDWARE*' -or (-not $sk -and ($sc -like '*BUSY*' -or $sc -like '*RESERVATION*'))) { $script:ScsiTally.Hardware++ }
        else { $script:ScsiTally.Other++ }
    }

    if ($Tune.ConsoleQuiet) {
        # Lines with no human value on screen at all.
        foreach ($p in $Tune.ConsoleDrop) { if ($tt -match $p) { return } }
        # Lines that repeat on every redumper command - the drive warnings and
        # the per-command header block - are worth seeing once, not twenty times.
        foreach ($p in $Tune.ConsoleShowOnce) {
            if ($tt -match $p) {
                if ($script:RdShownOnce.ContainsKey($p)) { return }
                $script:RdShownOnce[$p] = $true
                $c1 = 'Gray'
                if ($tt -match '(?i)\bwarning') { $c1 = 'Yellow' }
                Write-Host ('     ' + $tt) -ForegroundColor $c1
                if (-not $script:RdOnceNoteShown -and $tt -match '(?i)\bwarning') {
                    $script:RdOnceNoteShown = $true
                    Write-Host '     (warnings like this repeat on every redumper command - shown once; the .log keeps them all)' -ForegroundColor DarkGray
                }
                return
            }
        }
        # Collapse floods of near-identical lines (per-sector error spam):
        # same text with different numbers counts as the same line.
        $key = ($tt -replace '\d+', '#')
        $n = 1
        if ($script:RdSupCount.ContainsKey($key)) { $n = $script:RdSupCount[$key] + 1 }
        $script:RdSupCount[$key] = $n
        if ($n -eq ($Tune.ConsoleRepeatMax + 1)) {
            Write-Host '     ... more lines like that suppressed (every one of them is in the .log)' -ForegroundColor DarkGray
            return
        }
        if ($n -gt ($Tune.ConsoleRepeatMax + 1)) { return }
    }

    $col = 'Gray'
    if ($tt -match '(?i)\berror') { $col = 'Red' }
    elseif ($tt -match '(?i)\bwarning') { $col = 'Yellow' }
    elseif ($tt -match '(?i)\b(success|done|complete)\b') { $col = 'Green' }
    Write-Host ('     ' + $tt) -ForegroundColor $col

    if (-not $Tune.ConsoleQuiet) { return }

    # ---- plain-language translations, each printed once per disc ----
    # ECC and EDC error lists always arrive as a PAIR describing the same
    # sectors, so the note prints under the second line (EDC) and covers both.
    # Context matters: the disc's final sector failing is a drive limitation,
    # not damage - say so instead of just glowing red.
    if ($tt -match '^EDC errors: \d+ \(LBA: ([^)]+)\)') {
        if (-not $script:RdNoteShown.ContainsKey('edc')) {
            $script:RdNoteShown['edc'] = $true
            $lbas = @()
            foreach ($m in [regex]::Matches($Matches[1], '\d+')) { $lbas += [long]$m.Value }
            $note = 'both lines: sectors failing their factory checksums - the verdict and files-hit in the report decide whether this matters'
            if ($script:RdSectorCount -gt 0 -and $lbas.Count -gt 0) {
                $allTail = $true
                foreach ($l in $lbas) { if ($l -lt ($script:RdSectorCount - 2)) { $allTail = $false; break } }
                if ($allTail) { $note = "both lines point at the disc's FINAL sector - unreachable on most drives. Harmless, ignore it." }
            }
            Write-Host ('       ^ ' + $note) -ForegroundColor DarkCyan
        }
        return
    }
    foreach ($n in $Tune.ConsoleNotes) {
        if ($tt -match $n.Pattern) {
            if (-not $script:RdNoteShown.ContainsKey($n.Pattern)) {
                $script:RdNoteShown[$n.Pattern] = $true
                Write-Host ('       ^ ' + $n.Note) -ForegroundColor DarkCyan
            }
            break
        }
    }
}

# The display pump: reads redumper's captured output, renders \r progress
# updates on ONE redrawn line, filters full lines through Show-RdLine, keeps
# the viewport pinned to the bottom, and shows a life sign when redumper goes
# quiet. Optionally watches the error rate (Invoke-AdaptiveDump's job) and
# kills the read when the disc is clearly struggling at this speed.
# Returns @{ Code; Killed }.
function Invoke-RdDisplay {
    param([string]$ArgLine,
          [string[]]$LifeFiles = @(),
          [string]$WatchScram = '', [string]$WatchState = '',
          [int]$WatchSpeed = 0, [bool]$CanDrop = $false)

    $run = [RdRun]::Start($script:Rd, $ArgLine)
    $script:RdSupCount = @{}
    $script:RdLastBlank = $false

    $buf = ''
    $progressUp = $false
    $killed = $false
    $spin = '|/-\'
    $spinI = 0
    # live ETA state: (elapsed-seconds, position) samples over a ~90 s window
    $etaSamples = New-Object System.Collections.ArrayList
    $etaTotal = 1.0
    $outSw   = [System.Diagnostics.Stopwatch]::StartNew()   # since last redumper output
    $lifeSw  = [System.Diagnostics.Stopwatch]::StartNew()   # throttles the life-sign line
    $watchSw = [System.Diagnostics.Stopwatch]::StartNew()   # throttles the error-rate watch
    $allSw   = [System.Diagnostics.Stopwatch]::StartNew()

    while (-not $run.Done()) {
        $chunk = $run.ReadChunk(200)
        if ($chunk) {
            $outSw.Restart()
            $buf += $chunk
            while ($true) {
                $i = $buf.IndexOfAny([char[]]@([char]13, [char]10))
                if ($i -lt 0) { break }
                $seg = $buf.Substring(0, $i)
                $isCr = ($buf[$i] -eq [char]13)
                if ($isCr -and ($i + 1) -ge $buf.Length) { break }   # lone \r at buffer end: wait, may be \r\n
                if ($isCr -and $buf[$i + 1] -eq [char]10) { $isCr = $false; $buf = $buf.Substring($i + 2) }
                else { $buf = $buf.Substring($i + 1) }
                if ($isCr) {
                    if ($seg.Trim()) {
                        $line = ('     ' + $seg.TrimEnd())
                        # ---- live ETA, measured from redumper's own progress ----
                        # Preferred signal: 'LBA: pos/total' (sector-accurate);
                        # fallback: the '[ NN%]' figure. Rate comes from a
                        # sliding ~90 s window, so CAV speed-up is tracked.
                        $pos = [double]::NaN
                        $newTotal = $etaTotal
                        if ($seg -match 'LBA:\s+(-?\d+)/(\d+)') {
                            $pos = [double]$Matches[1]
                            $newTotal = [double]$Matches[2]
                        } elseif ($seg -match '\[\s*(\d+)%\]') {
                            $pos = [double]$Matches[1] / 100.0
                            $newTotal = 1.0
                        }
                        if (-not [double]::IsNaN($pos)) {
                            # A redumper run walks through stages (dump, lead-in,
                            # split per track, refine passes) inside ONE call.
                            # When progress restarts - position jumps backward or
                            # the total changes - the old rate is about a
                            # different job: start the measurement over.
                            if ($etaSamples.Count -gt 0 -and
                                ($newTotal -ne $etaTotal -or $pos -lt $etaSamples[$etaSamples.Count - 1][1])) {
                                $etaSamples.Clear()
                            }
                            $etaTotal = $newTotal
                            $nowS = $allSw.Elapsed.TotalSeconds
                            [void]$etaSamples.Add(@($nowS, $pos))
                            while ($etaSamples.Count -gt 2 -and ($nowS - $etaSamples[0][0]) -gt 90) { $etaSamples.RemoveAt(0) }
                            if ($etaSamples.Count -ge 2) {
                                $dt = $nowS - $etaSamples[0][0]
                                $dp = $pos - $etaSamples[0][1]
                                if ($dt -ge 10 -and $dp -gt 0) {
                                    $remain = ($etaTotal - $pos) * $dt / $dp
                                    if ($remain -ge 0 -and $remain -lt 360000) {
                                        $ts = [TimeSpan]::FromSeconds($remain)
                                        $etaTxt = if ($ts.TotalHours -ge 1) { $ts.ToString('h\:mm\:ss') } else { $ts.ToString('mm\:ss') }
                                        $line += ('   ETA ' + $etaTxt)
                                    }
                                }
                            }
                        }
                        Write-StatusLine $line
                        $progressUp = $true
                    }
                } else {
                    if ($progressUp) { Clear-StatusLine; $progressUp = $false }
                    Show-RdLine $seg
                }
            }
            Sync-ConsoleScroll
        } elseif ($outSw.ElapsedMilliseconds -gt 3000 -and $lifeSw.ElapsedMilliseconds -ge 1000) {
            # Some redumper builds go quiet when their output is redirected -
            # show elapsed time and the image size so a long read never looks hung.
            $lifeSw.Restart()
            $mb = ''
            foreach ($f in $LifeFiles) {
                if ($f -and (Test-Path -LiteralPath $f)) {
                    try { $mb = ('  ' + [math]::Round((Get-Item -LiteralPath $f).Length / 1MB) + ' MB read') } catch { }
                    break
                }
            }
            $line = ('     ' + $spin[$spinI % 4] + ' working  ' + $allSw.Elapsed.ToString('hh\:mm\:ss') + $mb)
            $spinI++
            Write-StatusLine $line
            $progressUp = $true
            Sync-ConsoleScroll
        }

        if ($CanDrop -and -not $killed -and $watchSw.ElapsedMilliseconds -ge 5000) {
            $watchSw.Restart()
            if ((Test-Path -LiteralPath $WatchScram) -and (Test-Path -LiteralPath $WatchState)) {
                try {
                    $read = [long]((Get-Item -LiteralPath $WatchScram).Length / 2352)
                    if ($read -ge $Tune.SpeedWatchMinSec) {
                        $r = [RdState]::ScanRange($WatchState, 588, ($read * 588))
                        $badSec = $r[0]
                        if ($badSec -ge 1) {
                            $density = 100.0 * $badSec / [double]$read
                            $spread  = 0.0
                            if ($r[2] -gt $r[1]) { $spread = 100.0 * ($r[2] - $r[1]) / [double]$read }
                            if ($density -ge $Tune.SpeedWatchDensity -and $spread -ge $Tune.SpeedWatchSpread) {
                                if ($progressUp) { Write-Host ''; $progressUp = $false }
                                Write-Host ''
                                $spdTxt = "speed $WatchSpeed"
                                if ($WatchSpeed -le 0 -or $WatchSpeed -ge 16) { $spdTxt = "the drive's maximum speed" }
                                Write-Warn2 ('This disc is reading badly at {0}: {1:N2}% of sectors have errors,' -f $spdTxt, $density)
                                Write-Warn2 ('spread over {0:N0}% of the disc. That is the pattern of a struggling read,' -f $spread)
                                Write-Warn2 ('not damage in one spot. Starting again at a lower speed.')
                                $killed = $true
                                $run.Kill()
                            }
                        }
                    }
                } catch { }
            }
        }
    }
    if ($buf) {
        # Final flush - a trailing \r fragment is the last progress state.
        foreach ($seg in ($buf -split "[`r`n]")) {
            if ($seg.Trim()) {
                if ($progressUp) { Clear-StatusLine; $progressUp = $false }
                Show-RdLine $seg
            }
        }
    }
    if ($progressUp) { Write-Host '' }
    $run.WaitExit()
    $code = $run.ExitCode
    # A process killed mid-run cannot exit 0: code 0 means redumper finished on
    # its own in the same instant - keep that dump, do not redo it slower.
    if ($killed -and $code -eq 0) { $killed = $false }
    Sync-ConsoleScroll
    return [pscustomobject]@{ Code = $code; Killed = $killed }
}

function Invoke-Rd {
    param([string[]]$RdArgs, [string]$LogPath, [string[]]$LifeFiles = @())
    # Commands that touch the drive get the per-drive overrides appended, so
    # the known profile applies to every read, not just the main dump.
    if ($script:DriveArgs.Count -gt 0 -and @($RdArgs -match '^--drive=').Count -gt 0) {
        $RdArgs = $RdArgs + $script:DriveArgs
    }
    $off = 0
    if ($LogPath -and (Test-Path -LiteralPath $LogPath)) {
        try { $off = (Get-Item -LiteralPath $LogPath).Length } catch { $off = 0 }
    }
    # The full three-line command echo is chaos on screen and already recorded
    # verbatim in the .log - show the short form unless quiet mode is off.
    if ($Tune.ConsoleQuiet) {
        $spdArg = @($RdArgs -match '^--speed=')
        $echo = '     $ redumper ' + $RdArgs[0]
        if ($spdArg.Count -gt 0) { $echo += '  ' + $spdArg[0] }
        Write-Host $echo -ForegroundColor DarkGray
    } else {
        Write-Host ('     $ redumper ' + ($RdArgs -join ' ')) -ForegroundColor DarkGray
    }

    # Nothing quotes for us, so do it here. image-path is already trimmed of
    # trailing backslashes, which would otherwise escape the closing quote.
    $quoted = @()
    foreach ($a in $RdArgs) {
        if ($a -match '[\s]') { $quoted += ('"' + $a + '"') } else { $quoted += $a }
    }

    $code = -1
    if (Initialize-RdRunner) {
        try {
            $r = Invoke-RdDisplay -ArgLine ($quoted -join ' ') -LifeFiles $LifeFiles
            $code = $r.Code
        } catch {
            Write-Err2 ('could not run redumper: ' + $_.Exception.Message)
            $code = -1
        }
    } else {
        # Fallback: let redumper own the console directly (no filtering).
        try {
            $proc = Start-Process -FilePath $script:Rd -ArgumentList $quoted `
                                  -NoNewWindow -Wait -PassThru -ErrorAction Stop
            $code = $proc.ExitCode
        } catch {
            Write-Err2 ('could not run redumper: ' + $_.Exception.Message)
            $code = -1
        }
    }

    $new = ''
    if ($LogPath) { $new = Get-LogSince -Path $LogPath -Offset $off }
    return [pscustomobject]@{ Code = $code; Log = $new }
}

# redumper's .state file holds one status byte per *unit* of the image:
#   CD  -> one byte per 4-byte sample, i.e. 588 bytes per 2352-byte raw sector
#   DVD/BD -> one byte per 2048-byte sector
# Rather than hard-code that, derive it from the image file actually on disk.
#   0 = never read / SCSI error   1 = C2 error
#   2 = good (C2 off)             3 = good (no C2)          4 = good
# The .log is always the authoritative record - this is the fast pre-check.
$script:StateScannerReady = $null

function Initialize-StateScanner {
    if ($null -ne $script:StateScannerReady) { return $script:StateScannerReady }
    $script:StateScannerReady = $false
    try {
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Collections.Generic;

public static class RdState
{
    // List the sector numbers whose state byte says bad (0 = never read /
    // SCSI error, 1 = C2). This is how DVD/BD images - which have no
    // per-sector checksum to scan - get the same damage-map treatment as CDs.
    public static int[] ListBad(string path, int unit, int maxList)
    {
        List<int> r = new List<int>();
        using (var fs = new System.IO.FileStream(path, System.IO.FileMode.Open,
                   System.IO.FileAccess.Read, System.IO.FileShare.ReadWrite, 1 << 20))
        {
            byte[] buf = new byte[1 << 20];
            long idx = 0, lastSec = -1;
            int n;
            while (r.Count < maxList && (n = fs.Read(buf, 0, buf.Length)) > 0)
            {
                for (int i = 0; i < n; i++)
                {
                    if (buf[i] > 1) continue;
                    long sec = unit > 1 ? (idx + i) / unit : (idx + i);
                    if (sec != lastSec)
                    {
                        r.Add((int)sec); lastSec = sec;
                        if (r.Count >= maxList) break;
                    }
                }
                idx += n;
            }
        }
        return r.ToArray();
    }

    // [0]=units [1]=badUnits [2]=badSectors [3..7]=count of values 0..4 [8]=other
    // Watch a dump in flight. The .state file is written as the read progresses,
    // so scanning only the part that corresponds to sectors already read gives a
    // live error rate. Counts value 1 (C2) only: value 0 is also the CD lead-in,
    // which no ordinary drive can read and which is not a fault.
    // r[0]=sectorsWithC2 r[1]=firstSector r[2]=lastSector r[3]=c2Units
    // (A sync-presence sampler used to live here. It could never work on the
    // .scram - the stream is shifted by the disc write offset, so sync is not
    // at fixed boundaries. The post-split NoSync figure in CdCheck.ScanBin is
    // the reliable version of that check.)
    public static long[] ScanRange(string path, int unit, long maxBytes)
    {
        long[] r = new long[4];
        r[1] = -1; r[2] = -1;
        using (var fs = new System.IO.FileStream(path, System.IO.FileMode.Open,
                   System.IO.FileAccess.Read, System.IO.FileShare.ReadWrite, 1 << 20))
        {
            long limit = Math.Min(maxBytes, fs.Length);
            byte[] buf = new byte[1 << 20];
            long idx = 0, lastSec = -1;
            while (idx < limit)
            {
                int want = (int)Math.Min((long)buf.Length, limit - idx);
                int n = fs.Read(buf, 0, want);
                if (n <= 0) break;
                for (int i = 0; i < n; i++)
                {
                    if (buf[i] != 1) continue;
                    r[3]++;
                    long sec = unit > 1 ? (idx + i) / unit : (idx + i);
                    if (sec != lastSec)
                    {
                        r[0]++; lastSec = sec;
                        if (r[1] < 0) r[1] = sec;
                        r[2] = sec;
                    }
                }
                idx += n;
            }
        }
        return r;
    }

    public static long[] Scan(string path, int unit)
    {
        long[] r = new long[9];
        using (var fs = new System.IO.FileStream(path, System.IO.FileMode.Open,
                   System.IO.FileAccess.Read, System.IO.FileShare.ReadWrite, 1 << 20))
        {
            byte[] buf = new byte[1 << 20];
            long idx = 0, lastBad = -1;
            int n;
            while ((n = fs.Read(buf, 0, buf.Length)) > 0)
            {
                for (int i = 0; i < n; i++)
                {
                    byte v = buf[i];
                    if (v < 5) r[3 + v]++; else r[8]++;
                    if (v <= 1)
                    {
                        r[1]++;
                        long sec = unit > 1 ? (idx + i) / unit : (idx + i);
                        if (sec != lastBad) { r[2]++; lastBad = sec; }
                    }
                }
                idx += n;
            }
            r[0] = idx;
        }
        return r;
    }
}
'@
        $script:StateScannerReady = $true
    } catch {
        $script:StateScannerReady = $false
    }
    return $script:StateScannerReady
}

function Get-StateUnit {
    param([string]$Out, [string]$Name, [string]$StatePath)
    try {
        $st = (Get-Item -LiteralPath $StatePath).Length
        if ($st -le 0) { return 1 }
        foreach ($pair in @(@(($Name + '.scram'), 2352), @(($Name + '.scm'), 2352), @(($Name + '.iso'), 2048))) {
            $f = Join-Path $Out $pair[0]
            if (-not (Test-Path -LiteralPath $f)) { continue }
            $len = (Get-Item -LiteralPath $f).Length
            if ($len -le 0) { continue }
            $sectors = [math]::Floor($len / $pair[1])
            if ($sectors -le 0) { continue }
            $u = [int][math]::Round($st / $sectors)
            if ($u -ge 1) { return $u }
        }
    } catch { }
    return 1
}

function Get-StateStats {
    param([string]$Path, [string]$Out = '', [string]$Name = '')
    # Only the fields callers actually consume: Known, Total, Bad.
    $res = [pscustomobject]@{ Known = $false; Total = 0; Bad = 0 }
    if (-not (Test-Path -LiteralPath $Path)) { return $res }
    $unit = 1
    if ($Out -and $Name) { $unit = Get-StateUnit -Out $Out -Name $Name -StatePath $Path }
    if (-not (Initialize-StateScanner)) { return $res }
    try {
        $r = [RdState]::Scan($Path, $unit)
        $res.Total = [long][math]::Floor($r[0] / [double]$unit)
        $res.Bad   = $r[2]
        $res.Known = $true
    } catch { }
    return $res
}

# redumper's own verdict on how much of the *data* is actually damaged, e.g.
#   errors detected, track: 1, sectors: {SKIP: 1, C2: 581}, samples: {SKIP: 6, C2: 45318}
# This is the number to trust. A raw .state scan also counts the CD lead-in, which
# a non-Plextor drive can never read and which is NOT damage - on a typical disc
# that alone is 45150 sectors, so a raw count reads ~45731 instead of the real 582.
# Only ever feed this the log slice from the current command: the .log file
# accumulates across runs, and older entries describe older, worse dumps.
function Get-TrackErrorCount {
    param([string]$LogText)
    if (-not $LogText) { return -1 }
    # One log slice can contain the same track reported more than once (a plain
    # split that refused, then the forced split). Keep the LAST figure per track
    # and sum across tracks - never sum repeats of the same track.
    $perTrack = @{}
    $order = @()
    foreach ($line in ($LogText -split "`r?`n")) {
        if ($line -notmatch 'errors detected,\s*track:\s*(\S+?),') { continue }
        $track = $Matches[1]
        if ($line -notmatch 'sectors:\s*\{([^}]*)\}') { continue }
        $sum = 0
        foreach ($mm in [regex]::Matches($Matches[1], '(?:SKIP|C2|Q)\s*:\s*(\d+)')) {
            $sum += [int]$mm.Groups[1].Value
        }
        if (-not $perTrack.ContainsKey($track)) { $order += $track }
        $perTrack[$track] = $sum
    }
    if ($order.Count -eq 0) { return -1 }
    $total = 0
    foreach ($t in $order) { $total += $perTrack[$t] }
    return $total
}

function Get-StateFingerprint {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try { return (Get-FileHash -LiteralPath $Path -Algorithm MD5).Hash } catch { return $null }
}

# Hash a file the way Get-FileHash does, but with a live progress + ETA line
# for big images - re-hashing a 25 GB Blu-ray in silence looks like a hang.
# Small files (under 256 MB) take the quiet fast path. Returns $null on any
# read failure, exactly like the try/catch around Get-FileHash it replaces.
function Get-FileHashEta {
    param([string]$Path, [string]$Algorithm = 'SHA1', [string]$Label = 'hashing')
    $len = 0L
    try { $len = (Get-Item -LiteralPath $Path -ErrorAction Stop).Length } catch { return $null }
    if ($len -lt 256MB) {
        try { return (Get-FileHash -LiteralPath $Path -Algorithm $Algorithm -ErrorAction Stop).Hash } catch { return $null }
    }
    if ($Label.Length -gt 44) { $Label = $Label.Substring(0, 41) + '...' }
    $ha = $null; $fs = $null
    try {
        $ha = [System.Security.Cryptography.HashAlgorithm]::Create($Algorithm)
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open,
                                     [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $buf = New-Object byte[] (4MB)
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $lastMs = 0L; $done = 0L
        while (($n = $fs.Read($buf, 0, $buf.Length)) -gt 0) {
            [void]$ha.TransformBlock($buf, 0, $n, $null, 0)
            $done += $n
            if ($sw.ElapsedMilliseconds - $lastMs -ge 500) {
                $lastMs = $sw.ElapsedMilliseconds
                $eta = ''
                if ($sw.Elapsed.TotalSeconds -ge 3 -and $done -gt 0) {
                    $remain = ($len - $done) * $sw.Elapsed.TotalSeconds / $done
                    if ($remain -ge 0 -and $remain -lt 360000) {
                        $ts = [TimeSpan]::FromSeconds($remain)
                        $etaTxt = if ($ts.TotalHours -ge 1) { $ts.ToString('h\:mm\:ss') } else { $ts.ToString('mm\:ss') }
                        $eta = '   ETA ' + $etaTxt
                    }
                }
                $pct = [int](100 * $done / $len)
                Write-StatusLine ('     ' + $Label + '  ' + $pct + '%' + $eta)
            }
        }
        [void]$ha.TransformFinalBlock($buf, 0, 0)
        Clear-StatusLine
        return ([BitConverter]::ToString($ha.Hash) -replace '-', '')
    } catch {
        try { Clear-StatusLine } catch { }
        return $null
    } finally {
        if ($fs) { $fs.Dispose() }
        if ($ha) { $ha.Dispose() }
    }
}

# Cheaper and sharper than hashing the whole .state: count the units that are
# still bad (byte 0 or 1). A pass "gained" only if this number went DOWN -
# refine can flip a 0 (SCSI error) to 1 (C2 error) without recovering a byte,
# and an all-file hash would count that as progress and earn a useless pass.
function Get-StateBadUnits {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return -1 }
    if (-not (Initialize-StateScanner)) { return -1 }
    try { return [long]([RdState]::Scan($Path, 1))[1] } catch { return -1 }
}

function Resolve-DumpFamily {
    param([string]$Out, [string]$Name)
    # .scram wins: a CD dump folder may also hold a convenience .iso made by
    # MAKE-ISO.bat, and that must not make us treat the dump as a DVD image.
    if (Test-Path -LiteralPath (Join-Path $Out ($Name + '.scram'))) { return 'CD' }
    if (Test-Path -LiteralPath (Join-Path $Out ($Name + '.scm')))   { return 'CD' }
    if (Test-Path -LiteralPath (Join-Path $Out ($Name + '.iso')))   { return 'ISO' }
    return 'UNKNOWN'
}

function Get-ErrorLines {
    param([string]$LogText)
    if (-not $LogText) { return @() }
    # A rotted disc can log one line per errored sector; array += per line goes
    # quadratic on tens of thousands of them, and only 60 are ever shown.
    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    $list = New-Object 'System.Collections.Generic.List[string]'
    foreach ($l in ($LogText -split "`r?`n")) {
        $t = $l.Trim()
        if (-not $t) { continue }
        if ($t -notmatch '(?i)\b(error|errors|warning|mismatch|unrecoverable|skipped)\b') { continue }
        if ($t -match '(?i)^\$ redumper') { continue }
        if ($seen.Add($t)) {
            [void]$list.Add($t)
            if ($list.Count -ge 500) { break }
        }
    }
    return $list.ToArray()
}

function Save-Dat {
    param([string]$LogText, [string]$Out, [string]$Name)
    if (-not $LogText) { return $null }
    $roms = @()
    foreach ($l in ($LogText -split "`r?`n")) { if ($l -match '<rom\s') { $roms += $l.Trim() } }
    if ($roms.Count -eq 0) { return $null }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('<?xml version="1.0"?>')
    [void]$sb.AppendLine('<datafile>')
    [void]$sb.AppendLine(('  <game name="' + ($Name -replace '&', '&amp;' -replace '"', '&quot;' -replace '<', '&lt;') + '">'))
    foreach ($r in $roms) { [void]$sb.AppendLine('    ' + $r) }
    [void]$sb.AppendLine('  </game>')
    [void]$sb.AppendLine('</datafile>')
    $p = Join-Path $Out ($Name + '.dat')
    Write-Utf8 -Path $p -Text $sb.ToString()
    return $p
}

function Get-DatRoms {
    param([string]$DatPath)
    $roms = @()
    if (-not (Test-Path -LiteralPath $DatPath)) { return $roms }
    # The .dat is redumper-authored XML: UTF-8, no BOM. Without saying so,
    # PS 5.1 reads it as ANSI and a Danish filename comes out mangled - the
    # original cause of the "MISSING" false alarm on Peter Pedal.
    foreach ($l in (Get-Content -LiteralPath $DatPath -Encoding UTF8)) {
        if ($l -notmatch '<rom\s') { continue }
        $n = ''; $sz = ''; $md5 = ''; $sha = ''; $crc = ''
        if ($l -match 'name="([^"]*)"')  { $n   = $Matches[1] }
        # The .dat is XML, so '&' in a disc name is stored as '&amp;' - undo
        # the escaping or the name never matches the real file ('Peddersen
        # &amp; Findus...' vs 'Peddersen & Findus...') and the hash check
        # leans on the size fallback for no good reason.
        if ($n -match '&') {
            $n = $n -replace '&lt;', '<' -replace '&gt;', '>' -replace '&quot;', '"' -replace '&apos;', "'" -replace '&amp;', '&'
        }
        if ($l -match 'size="([^"]*)"')  { $sz  = $Matches[1] }
        if ($l -match 'md5="([^"]*)"')   { $md5 = $Matches[1] }
        if ($l -match 'sha1="([^"]*)"')  { $sha = $Matches[1] }
        if ($l -match 'crc="([^"]*)"')   { $crc = $Matches[1] }
        if ($n) {
            $roms += [pscustomobject]@{ Name = $n; Size = $sz; MD5 = $md5; SHA1 = $sha; CRC = $crc }
        }
    }
    return $roms
}

# ============================================================================
#  Disc analysis: what IS this disc, and are its errors damage or by design?
# ============================================================================

$script:AnalyzerReady = $null
function Initialize-Analyzer {
    if ($null -ne $script:AnalyzerReady) { return $script:AnalyzerReady }
    $script:AnalyzerReady = $false
    try {
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.IO;
using System.Collections.Generic;

public static class CdCheck
{
    // Live progress + ETA for the whole-image passes. Only speaks when the
    // image is big enough for the wait to be felt (small files finish before
    // a human could read the line), throttled to two updates a second, and
    // wipes its own line when the pass ends so normal output stays clean.
    const long ProgMin = 256L << 20;
    static int sLen = 0;
    static void Prog(string label, long pos, long total, System.Diagnostics.Stopwatch sw, ref long lastMs) {
        if (total < ProgMin || total <= 0) return;
        long ms = sw.ElapsedMilliseconds;
        if (ms - lastMs < 500) return;
        lastMs = ms;
        string eta = "";
        if (ms > 3000 && pos > 0) {
            double remain = (total - pos) * (ms / 1000.0) / pos;
            if (remain >= 0 && remain < 360000) {
                TimeSpan t = TimeSpan.FromSeconds(remain);
                eta = "   ETA " + (t.TotalHours >= 1 ? t.ToString("h\\:mm\\:ss") : t.ToString("mm\\:ss"));
            }
        }
        // Measure the console EVERY write and never exceed it - a mid-pass
        // window resize must not turn the redraw into a wrapping staircase.
        // Pad only enough to erase the previous write, not the full width.
        try {
            string line = "     " + label + "  " + (int)(100 * pos / total) + "%" + eta;
            int max = Console.WindowWidth - 1;
            if (max < 23) max = 23;
            if (line.Length > max) line = line.Substring(0, max);
            int pad = sLen - line.Length;
            if (pad < 0) pad = 0;
            if (line.Length + pad > max) pad = max - line.Length;
            Console.Write("\r" + line + new string(' ', pad));
            sLen = line.Length;
        } catch { }
    }
    static void ProgDone(long total) {
        if (total < ProgMin) return;
        try {
            int max = Console.WindowWidth - 1;
            if (max < 23) max = 23;
            int n = sLen < max ? sLen : max;
            if (n < 0) n = 0;
            Console.Write("\r" + new string(' ', n) + "\r");
        } catch { }
        sLen = 0;
    }

    static uint[] T = new uint[256];
    static CdCheck() {
        for (uint i = 0; i < 256; i++) {
            uint e = i;
            for (int j = 0; j < 8; j++) e = (e >> 1) ^ (((e & 1) != 0) ? 0xD8018001u : 0u);
            T[i] = e;
        }
    }
    static uint Edc(byte[] b, int off, int len) {
        uint e = 0;
        for (int i = 0; i < len; i++) e = (e >> 8) ^ T[(int)((e ^ b[off + i]) & 0xFF)];
        return e;
    }

    // Every Mode 1 sector carries a CRC-32 (EDC) written by the pressing plant.
    // Recomputing it proves the bytes we hold are the bytes that were pressed.
    // Every real CD data sector begins with the 12-byte sync pattern
    // 00 FF FF FF FF FF FF FF FF FF FF 00. Without checking it, a sector full of
    // noise whose 16th byte happens to be 0x01 gets mistaken for a Mode 1 sector
    // and then "fails" a checksum it never had - which reads as silent corruption
    // when the truth is that there is no sector there at all.
    static bool HasSync(byte[] s) {
        if (s[0] != 0x00 || s[11] != 0x00) return false;
        for (int i = 1; i <= 10; i++) if (s[i] != 0xFF) return false;
        return true;
    }

    // r[0]=sectors r[1]=mode1 r[2]=edcMismatch r[3]=filler r[4]=mode2
    // r[5]=edcBadNotFiller r[6]=noSync r[7]=firstNoSyncLba
    // r[8]=start of the longest unbroken noSync run r[9]=its length
    // badLbas collects sectors that read but fail their EDC; unreadLbas collects
    // sectors that were never read at all (whole-sector 0x55 filler). Both are
    // damage as far as the verdict and the files-hit list are concerned.
    public static long[] ScanBin(string path, List<int> badLbas, List<int> unreadLbas, int maxList) {
        long[] r = new long[10];
        r[7] = -1; r[8] = -1;
        long runStart = -1, runLen = 0;
        using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 1 << 20)) {
            var sw = System.Diagnostics.Stopwatch.StartNew(); long lastMs = 0;
            byte[] s = new byte[2352];
            int lba = 0;
            try {
            while (true) {
                int got = 0, n;
                while (got < 2352 && (n = fs.Read(s, got, 2352 - got)) > 0) got += n;
                if (got < 2352) break;
                r[0]++;
                if ((r[0] & 0x3FF) == 0) Prog("checking every sector's checksum", fs.Position, fs.Length, sw, ref lastMs);
                bool filler = true;
                for (int i = 16; i < 2064; i++) if (s[i] != 0x55) { filler = false; break; }
                if (filler) r[3]++;
                if (!HasSync(s)) {
                    if (!filler) {
                        r[6]++;
                        if (r[7] < 0) r[7] = lba;
                        if (runStart < 0) { runStart = lba; runLen = 0; }
                        runLen++;
                        if (runLen > r[9]) { r[9] = runLen; r[8] = runStart; }
                    } else if (unreadLbas != null && unreadLbas.Count < maxList) {
                        unreadLbas.Add(lba);
                    }
                    lba++;
                    continue;
                }
                runStart = -1; runLen = 0;
                if (s[15] == 1) {
                    r[1]++;
                    uint stored = (uint)s[2064] | ((uint)s[2065] << 8) | ((uint)s[2066] << 16) | ((uint)s[2067] << 24);
                    if (Edc(s, 0, 2064) != stored) {
                        r[2]++;
                        if (!filler) r[5]++;
                        if (badLbas != null && badLbas.Count < maxList) badLbas.Add(lba);
                    }
                } else if (s[15] == 2) r[4]++;
                lba++;
            }
            // finally: an IO error mid-pass must still erase the progress line
            } finally { ProgDone(fs.Length); }
        }
        return r;
    }

    // Compare two independent reads of the same disc, sector by sector, and say
    // WHY they differ: a sector one read recovered and the other did not is good
    // news; two different real readings of the same sector is a drive misreading.
    // r[0]=compared r[1]=identical r[2]=bothUnread r[3]=onlyBHas r[4]=onlyAHas
    // r[5]=bothRealButDiffer r[6]=sectorsA r[7]=sectorsB
    public static long[] CompareImages(string pa, string pb, int secSize, int dataOff, int dataLen) {
        long[] r = new long[8];
        using (var fa = new FileStream(pa, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 1 << 20))
        using (var fb = new FileStream(pb, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 1 << 20)) {
            r[6] = fa.Length / secSize;
            r[7] = fb.Length / secSize;
            long n = Math.Min(r[6], r[7]);
            var sw = System.Diagnostics.Stopwatch.StartNew(); long lastMs = 0;
            byte[] a = new byte[secSize];
            byte[] b = new byte[secSize];
            try {
            for (long i = 0; i < n; i++) {
                if (!Fill(fa, a) || !Fill(fb, b)) break;
                r[0]++;
                if ((i & 0x3FF) == 0) Prog("comparing the two reads", i * secSize, n * secSize, sw, ref lastMs);
                bool fillerA = IsFiller(a, dataOff, dataLen);
                bool fillerB = IsFiller(b, dataOff, dataLen);
                bool same = true;
                for (int k = 0; k < secSize; k++) if (a[k] != b[k]) { same = false; break; }
                if (same) { r[1]++; if (fillerA) r[2]++; continue; }
                if (fillerA && !fillerB) { r[3]++; }
                else if (!fillerA && fillerB) { r[4]++; }
                else { r[5]++; }
            }
            } finally { ProgDone(n * secSize); }
        }
        return r;
    }
    static bool Fill(FileStream fs, byte[] buf) {
        int got = 0, n;
        while (got < buf.Length && (n = fs.Read(buf, got, buf.Length - got)) > 0) got += n;
        return got == buf.Length;
    }
    static bool IsFiller(byte[] s, int off, int len) {
        for (int i = off; i < off + len; i++) if (s[i] != 0x55) return false;
        return true;
    }

    // A Mode 1 raw sector is 16 bytes of sync/header, 2048 bytes of user data,
    // then 288 bytes of error correction. An ISO is just the user data, so the
    // conversion is mechanical - no re-encoding, no quality loss.
    // The data area of EVERY sector is written, unread (0x55 filler) ones
    // included: skipping them would shift every later sector 2048 bytes back
    // and break every ISO9660 directory LBA after the first bad sector.
    // r[0]=sectorsWritten r[1]=nonMode1 r[2]=fillerCopied
    public static long[] BinToIso(string binPath, string isoPath) {
        long[] r = new long[3];
        using (var fi = new FileStream(binPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 1 << 20))
        using (var fo = new FileStream(isoPath, FileMode.Create, FileAccess.Write, FileShare.None, 1 << 20)) {
            var sw = System.Diagnostics.Stopwatch.StartNew(); long lastMs = 0;
            byte[] s = new byte[2352];
            try {
            while (true) {
                int got = 0, n;
                while (got < 2352 && (n = fi.Read(s, got, 2352 - got)) > 0) got += n;
                if (got < 2352) break;
                if (s[15] != 1) { r[1]++; if (IsFiller(s, 16, 2048)) r[2]++; }
                fo.Write(s, 16, 2048);
                r[0]++;
                if ((r[0] & 0x3FF) == 0) Prog("building the mountable copy", fi.Position, fi.Length, sw, ref lastMs);
            }
            } finally { ProgDone(fi.Length); }
        }
        return r;
    }

    // Flat 2048-byte images (DVD / BD) have no per-sector checksum to verify.
    public static long[] ScanIso(string path) {
        long[] r = new long[6];
        var fi = new FileInfo(path);
        r[0] = fi.Length / 2048;
        return r;
    }
}
'@
        $script:AnalyzerReady = $true
    } catch { $script:AnalyzerReady = $false }
    return $script:AnalyzerReady
}

# --------------------------------------------------------------- raw reader --
function New-SectorReader {
    param([string]$Path, [int]$SectorSize, [int]$DataOffset)
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open,
                                 [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    return [pscustomobject]@{ FS = $fs; SectorSize = $SectorSize; DataOffset = $DataOffset }
}
function Read-Sector {
    param($Reader, [int]$Lba)
    $buf = New-Object byte[] 2048
    $pos = [long]$Lba * $Reader.SectorSize + $Reader.DataOffset
    if ($pos -lt 0 -or ($pos + 2048) -gt $Reader.FS.Length) { return $null }
    [void]$Reader.FS.Seek($pos, [System.IO.SeekOrigin]::Begin)
    $got = 0
    while ($got -lt 2048) {
        $n = $Reader.FS.Read($buf, $got, 2048 - $got)
        if ($n -le 0) { break }
        $got += $n
    }
    if ($got -lt 2048) { return $null }
    return $buf
}
function Get-Le32 { param([byte[]]$B, [int]$O)
    return [long]$B[$O] -bor ([long]$B[$O+1] -shl 8) -bor ([long]$B[$O+2] -shl 16) -bor ([long]$B[$O+3] -shl 24)
}

# ------------------------------------------------------------ ISO9660 walker --
function Read-IsoTree {
    param($Reader, [int]$MaxFiles = 30000)
    $out = [pscustomobject]@{ Label=''; Joliet=''; Files=@(); Dirs=0; Ok=$false; Created=''; VolSize=[long]0 }
    $pvd = Read-Sector $Reader 16
    if (-not $pvd) { return $out }
    if ([System.Text.Encoding]::ASCII.GetString($pvd,1,5) -ne 'CD001') { return $out }
    # cp1252, not ASCII: ISO9660 labels are ASCII by spec, but sloppy mastering
    # tools write Latin-1 high-bit letters here - ASCII would flatten those to
    # '?' forever, while cp1252 decodes ASCII identically and loses nothing.
    $out.Label = ([System.Text.Encoding]::GetEncoding(1252).GetString($pvd,40,32)).Trim()
    # Volume space size at PVD offset 80: how many sectors the filesystem SAYS
    # the volume has. An image shorter than this is a partial (interrupted) dump.
    $out.VolSize = Get-Le32 $pvd 80
    # Volume creation date at PVD offset 813: when this disc was MASTERED -
    # provenance the label alone cannot give.
    try {
        $ds = [System.Text.Encoding]::ASCII.GetString($pvd, 813, 14)
        if ($ds -match '^(\d{4})(\d{2})(\d{2})(\d{2})(\d{2})\d{2}$' -and $Matches[1] -ne '0000') {
            $out.Created = ('{0}-{1}-{2} {3}:{4}' -f $Matches[1], $Matches[2], $Matches[3], $Matches[4], $Matches[5])
        }
    } catch { }

    $rootLba  = Get-Le32 $pvd 158
    $rootSize = Get-Le32 $pvd 166
    $unicode  = $false
    # Joliet lives in a supplementary volume descriptor (type 2) further along.
    # Type 2 alone is not proof: an ISO9660:1999 enhanced descriptor is also
    # type 2 but its names are NOT UCS-2. Only the UCS escape sequence at bytes
    # 88-90 (25 2F 40/43/45) marks real Joliet - without this check those discs
    # would have every filename decoded as UTF-16 garbage.
    for ($l = 17; $l -lt 32; $l++) {
        $d = Read-Sector $Reader $l
        if (-not $d) { break }
        if ([System.Text.Encoding]::ASCII.GetString($d,1,5) -ne 'CD001') { break }
        if ($d[0] -eq 255) { break }
        if ($d[0] -eq 2 -and $d[88] -eq 0x25 -and $d[89] -eq 0x2F -and
            ($d[90] -eq 0x40 -or $d[90] -eq 0x43 -or $d[90] -eq 0x45)) {
            # Joliet: same extents, but names are UTF-16BE and actually readable
            $out.Joliet = ([System.Text.Encoding]::BigEndianUnicode.GetString($d,40,32)).Trim([char]0,' ')
            $rootLba  = Get-Le32 $d 158
            $rootSize = Get-Le32 $d 166
            $unicode  = $true
            break
        }
    }
    $totalSec = [long][math]::Floor($Reader.FS.Length / $Reader.SectorSize)
    $files = New-Object System.Collections.ArrayList
    $queue = New-Object System.Collections.Queue
    [void]$queue.Enqueue(@{ Lba=$rootLba; Size=$rootSize; Path='' })
    $seen = @{}
    $dirs = 0

    while ($queue.Count -gt 0 -and $files.Count -lt $MaxFiles) {
        $cur = $queue.Dequeue()
        $key = '' + $cur.Lba
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true
        $dirs++
        $nsec = [int][math]::Ceiling($cur.Size / 2048.0)
        if ($nsec -gt 4096) { $nsec = 4096 }
        for ($i = 0; $i -lt $nsec; $i++) {
            $d = Read-Sector $Reader ([int]($cur.Lba + $i))
            if (-not $d) { continue }
            # An unread directory sector is 2048 bytes of 0x55, and 0x55 bytes
            # happen to parse as ~24 plausible records of 1.4 GB phantom files
            # (len=0x55 with the name overrunning it). Skip filler outright and
            # require every record to actually contain its own name.
            $fill = $true
            for ($q = 0; $q -lt 2048; $q += 64) { if ($d[$q] -ne 0x55) { $fill = $false; break } }
            if ($fill) { continue }
            $p = 0
            while ($p -lt 2048) {
                $len = $d[$p]
                if ($len -eq 0) { break }
                if (($p + $len) -gt 2048) { break }
                $nameLen = $d[$p+32]
                if ($nameLen -gt 0 -and ($p+33+$nameLen) -le 2048 -and $len -ge (33 + $nameLen)) {
                    $ext  = Get-Le32 $d ($p+2)
                    $size = Get-Le32 $d ($p+10)
                    $flags = $d[$p+25]
                    $nb = New-Object byte[] $nameLen
                    [Array]::Copy($d, $p+33, $nb, 0, $nameLen)
                    if ($unicode) { $name = [System.Text.Encoding]::BigEndianUnicode.GetString($nb) }
                    # cp1252 for the same reason as the volume label: a non-
                    # Joliet disc with high-bit letters in its names keeps them
                    # instead of getting permanent '?' marks in the manifest.
                    else { $name = [System.Text.Encoding]::GetEncoding(1252).GetString($nb) }
                    $isSelf = ($nameLen -eq 1 -and ($nb[0] -eq 0 -or $nb[0] -eq 1))
                    if (-not $isSelf -and $ext -ge 0 -and $ext -lt $totalSec) {
                        $name = ($name -split ';')[0]
                        $full = if ($cur.Path) { $cur.Path + '\' + $name } else { $name }
                        if (($flags -band 2) -ne 0) {
                            if ($queue.Count -lt 5000) { [void]$queue.Enqueue(@{ Lba=$ext; Size=$size; Path=$full }) }
                        } else {
                            # A corrupt size field would send the files-hit scan
                            # chasing gigabytes that are not on the disc.
                            $maxB = ($totalSec - $ext) * 2048
                            if ($size -gt $maxB) { $size = $maxB }
                            [void]$files.Add([pscustomobject]@{ Path=$full; Name=$name; Lba=[int]$ext; Size=[long]$size })
                        }
                    }
                }
                $p += $len
            }
        }
    }
    $out.Files = $files.ToArray()
    $out.Dirs = $dirs
    $out.Ok = $true
    return $out
}

# --------------------------------------------------- Apple / HFS (Mac) side --
function Get-MacVolume {
    param($Reader, [int]$TotalSectors)
    $res = [pscustomobject]@{ Present=$false; Name=''; Created=''; Modified=''; SizeMB=0
                              SizeBytes=0; MdbLba=-1; AltMdbLba=-1; Apm=''; Kind='' }
    # An HFS volume always mirrors its master directory block near the volume end,
    # so the tail of the disc is the cheapest reliable place to find one. Also
    # check the head, for Mac-only discs whose volume starts at LBA 0.
    $cands = @()
    for ($i = 1; $i -le 24; $i++) { $cands += ($TotalSectors - $i) }
    for ($i = 0; $i -lt 64; $i++) { $cands += $i }
    foreach ($lba in $cands) {
        if ($lba -lt 0) { continue }
        $d = Read-Sector $Reader $lba
        if (-not $d) { continue }
        for ($off = 0; $off -lt 2048; $off += 512) {
            $sig = ('{0:X2}{1:X2}' -f $d[$off], $d[$off+1])
            if ($sig -eq '482B') {
                # HFS+ volume header - a completely different layout from the
                # HFS MDB: version BE16 at +2 (4 = HFS+, 5 = HFSX), createDate
                # at +16, modifyDate at +20, blockSize BE32 at +40, totalBlocks
                # BE32 at +44. The volume name is not in the header at all - it
                # lives in the catalog file.
                $ver = [int]$d[$off+2] * 256 + $d[$off+3]
                if ($ver -ne 4 -and $ver -ne 5) { continue }
                $bsize  = ([long]$d[$off+40] -shl 24) -bor ([long]$d[$off+41] -shl 16) -bor ([long]$d[$off+42] -shl 8) -bor $d[$off+43]
                $blocks = ([long]$d[$off+44] -shl 24) -bor ([long]$d[$off+45] -shl 16) -bor ([long]$d[$off+46] -shl 8) -bor $d[$off+47]
                if ($bsize -lt 512 -or $bsize -gt 67108864) { continue }
                $crd = ([long]$d[$off+16] -shl 24) -bor ([long]$d[$off+17] -shl 16) -bor ([long]$d[$off+18] -shl 8) -bor $d[$off+19]
                $lsm = ([long]$d[$off+20] -shl 24) -bor ([long]$d[$off+21] -shl 16) -bor ([long]$d[$off+22] -shl 8) -bor $d[$off+23]
                $epoch = New-Object DateTime(1904,1,1)
                $res.Present = $true
                $res.Kind = 'HFS+'
                $res.Name = '(name lives in the catalog)'
                try { $res.Created  = $epoch.AddSeconds($crd).ToString('yyyy-MM-dd HH:mm') } catch { }
                try { $res.Modified = $epoch.AddSeconds($lsm).ToString('yyyy-MM-dd HH:mm') } catch { }
                $res.SizeBytes = $blocks * $bsize
                $res.SizeMB = [math]::Round(($blocks * $bsize) / 1MB, 1)
                if ($lba -gt ($TotalSectors - 32)) { $res.AltMdbLba = $lba } else { $res.MdbLba = $lba }
                break
            }
            if ($sig -ne '4244') { continue }
            $nameLen = $d[$off+36]
            if ($nameLen -lt 1 -or $nameLen -gt 27) { continue }
            $nb = New-Object byte[] $nameLen
            [Array]::Copy($d, $off+37, $nb, 0, $nameLen)
            $name = ''
            try { $name = [System.Text.Encoding]::GetEncoding(10000).GetString($nb) }
            catch { $name = [System.Text.Encoding]::ASCII.GetString($nb) }
            $blocks = [long]$d[$off+18] * 256 + $d[$off+19]
            $bsize  = ([long]$d[$off+20] -shl 24) -bor ([long]$d[$off+21] -shl 16) -bor ([long]$d[$off+22] -shl 8) -bor $d[$off+23]
            if ($bsize -le 0 -or $bsize -gt 67108864) { continue }
            $crd = ([long]$d[$off+2] -shl 24) -bor ([long]$d[$off+3] -shl 16) -bor ([long]$d[$off+4] -shl 8) -bor $d[$off+5]
            $lsm = ([long]$d[$off+6] -shl 24) -bor ([long]$d[$off+7] -shl 16) -bor ([long]$d[$off+8] -shl 8) -bor $d[$off+9]
            $epoch = New-Object DateTime(1904,1,1)
            $res.Present = $true
            $res.Kind = 'HFS'
            $res.Name = $name
            try { $res.Created  = $epoch.AddSeconds($crd).ToString('yyyy-MM-dd HH:mm') } catch { }
            try { $res.Modified = $epoch.AddSeconds($lsm).ToString('yyyy-MM-dd HH:mm') } catch { }
            $res.SizeBytes = $blocks * $bsize
            $res.SizeMB = [math]::Round(($blocks * $bsize) / 1MB, 1)
            if ($lba -gt ($TotalSectors - 32)) { $res.AltMdbLba = $lba } else { $res.MdbLba = $lba }
            break
        }
        if ($res.Present -and $res.MdbLba -ge 0) { break }
    }
    # HFS mirrors its MDB at the volume end. If only the alternate turned up,
    # step back by the volume size to find the primary and confirm the extent.
    if ($res.Present -and $res.MdbLba -lt 0 -and $res.AltMdbLba -ge 0 -and $res.SizeBytes -gt 0) {
        $est = [int]($res.AltMdbLba - [math]::Floor($res.SizeBytes / 2048.0))
        for ($k = -32; $k -le 32; $k++) {
            $probe = $est + $k
            if ($probe -lt 0 -or $probe -ge $TotalSectors) { continue }
            $d = Read-Sector $Reader $probe
            if (-not $d) { continue }
            # The MDB sits 1024 bytes into its volume, so it can land at any
            # 512-byte slot of a 2048-byte CD sector - check all four, the way
            # the discovery loop above does.
            for ($mo = 0; $mo -lt 2048; $mo += 512) {
                if (($d[$mo] -eq 0x42 -and $d[$mo+1] -eq 0x44) -or
                    ($d[$mo] -eq 0x48 -and $d[$mo+1] -eq 0x2B)) { $res.MdbLba = $probe; break }
            }
            if ($res.MdbLba -ge 0) { break }
        }
    }

    # Apple Partition Map lives at LBA 0; on a hybrid disc it is what tells a Mac
    # where the HFS volume starts, so losing it matters even if HFS is intact.
    $d0 = Read-Sector $Reader 0
    if ($d0) {
        $allFiller = $true
        for ($i = 0; $i -lt 512; $i++) { if ($d0[$i] -ne 0x55) { $allFiller = $false; break } }
        if ($d0[0] -eq 0x45 -and $d0[1] -eq 0x52) { $res.Apm = 'present' }
        elseif ($allFiller) { $res.Apm = 'LOST (LBA 0 unreadable)' }
        else { $res.Apm = 'none' }
    }
    return $res
}

# ------------------------------------------------------- copy protection ----
$script:ProtSigs = @(
    @{ Name='SafeDisc';  Files=@('00000001.TMP','SECDRV.SYS','DRVMGT.DLL') }
    @{ Name='SecuROM';   Files=@('CMS16.DLL','CMS_95.DLL','CMS_NT.DLL','SINTF32.DLL','SINTFNT.DLL','SINTF16.DLL') }
    @{ Name='LaserLock'; Files=@('NOMOUSE.SP','LASERLOK.IN','LASERLOK.O10','LASERLOK.O11') }
    @{ Name='StarForce'; Files=@('PROTECT.DLL','PROTECT.EXE','PSA.EXE') }
    @{ Name='CD-Cops';   Files=@('CDCOPS.DLL') }
    @{ Name='TAGES';     Files=@('TAGES.SYS','DEVOBJ.DLL') }
)
function Get-ProtectionFromFiles {
    param($Files)
    $names = @{}
    foreach ($f in $Files) { $names[$f.Name.ToUpper()] = $true }
    $found = @()
    foreach ($sig in $script:ProtSigs) {
        $hit = 0
        foreach ($n in $sig.Files) { if ($names.ContainsKey($n)) { $hit++ } }
        if ($hit -ge 2) { $found += $sig.Name }
        elseif ($hit -eq 1 -and $sig.Name -eq 'SafeDisc') { $found += ($sig.Name + ' (partial match)') }
    }
    return $found
}

# --------------------------------------------- damage vs protection verdict --
function Get-ErrorPattern {
    param([int[]]$BadLbas, [int]$TotalSectors, [bool]$ProtectionFound, [bool]$Unallocated = $false)
    $r = [pscustomobject]@{ Verdict='CLEAN'; Detail=''; Adjacent=0; Runs=0; LongestRun=0
                            Band=''; Trailing=0 }
    $n = $BadLbas.Count
    if ($n -eq 0) { $r.Detail = 'No bad sectors.'; return $r }

    $sorted = @($BadLbas | Sort-Object)

    # Sectors missing in an unbroken run at the very END of the disc almost always
    # mean the disc declares more space than was actually recorded, or the drive
    # cannot reach the last of the lead-out. That is not damage to the contents,
    # so measure it and set it aside before judging the rest.
    $trail = 0
    if ($TotalSectors -gt 0) {
        $expect = $TotalSectors - 1
        for ($i = $n - 1; $i -ge 0; $i--) {
            if ($sorted[$i] -ne $expect) { break }
            $trail++; $expect--
        }
    }
    $r.Trailing = $trail
    if ($trail -gt 0 -and $trail -lt $n) {
        $sorted = @($sorted[0..($n - $trail - 1)])
        $n = $sorted.Count
    } elseif ($trail -gt 0 -and $trail -eq $n) {
        $r.Verdict = 'TRAILING ONLY'
        $r.Detail = "The only sectors missing are the last $trail on the disc. That normally means the disc declares more space than was written to it, not that anything is damaged. Every file is intact."
        return $r
    }

    if ($n -eq 1 -and $sorted[0] -eq 0) {
        $r.Verdict = 'PREGAP'
        $r.Detail = 'Only LBA 0 is missing. On a negative-write-offset disc that means the drive could not read the pre-gap, not that the disc is damaged. A drive that reads lead-in (e.g. Plextor) would recover it.'
        return $r
    }

    $adj = 0; $runs = 0; $longest = 1; $cur = 1
    for ($i = 1; $i -lt $n; $i++) {
        if ($sorted[$i] -eq ($sorted[$i-1] + 1)) { $adj++; $cur++ }
        else { if ($cur -gt 1) { $runs++ }; if ($cur -gt $longest) { $longest = $cur }; $cur = 1 }
    }
    if ($cur -gt 1) { $runs++ }
    if ($cur -gt $longest) { $longest = $cur }
    $r.Adjacent = $adj; $r.Runs = $runs; $r.LongestRun = $longest

    $lo = $sorted[0]; $hi = $sorted[$n-1]
    $nonZero = @($sorted | Where-Object { $_ -ne 0 })
    if ($nonZero.Count -gt 0) { $lo = $nonZero[0]; $hi = $nonZero[$nonZero.Count-1] }
    $span = $hi - $lo + 1
    $r.Band = "LBA $lo - $hi"
    $adjRatio = if ($n -gt 1) { $adj / [double]($n - 1) } else { 0 }
    $bandFrac = if ($TotalSectors -gt 0) { $span / [double]$TotalSectors } else { 1 }

    if ($adjRatio -lt 0.10 -and $bandFrac -lt 0.35 -and $span -gt 100) {
        if ($ProtectionFound) {
            $r.Verdict = 'PROTECTION'
            $extra = ''
            if ($Unallocated) { $extra = ' They also sit in space that no file on the disc claims, which is how these rings are laid out.' }
            $r.Detail = "Bad sectors sit in one band ($($r.Band)) with almost no consecutive pairs ($adj of $($n-1)), and protection files are present.$extra This is a deliberately unreadable ring - the disc working as designed, not damage. No drive will read these."
        } elseif ($Unallocated) {
            $r.Verdict = 'LIKELY PROTECTION'
            $r.Detail = "Bad sectors sit in one band ($($r.Band)), have almost no consecutive pairs ($adj of $($n-1)), and fall in space no file claims. Damage does not politely avoid your files - this pattern is deliberate."
        } else {
            $r.Verdict = 'LIKELY PROTECTION'
            $r.Detail = "Bad sectors sit in one band ($($r.Band)) with almost no consecutive pairs ($adj of $($n-1)). Physical damage produces consecutive runs, so this pattern looks deliberate even though no protection files were identified."
        }
    }
    elseif ($n -le 60 -and $longest -le 3) {
        # A scratch takes out a run of sectors. A dozen isolated ones, no run longer
        # than three, is surface specks - not something a second drive usually beats.
        $r.Verdict = 'MINOR'
        $r.Detail = "$n scattered bad sectors, longest run $longest. That is surface marks, not a scratch or rot. The refine passes have already had a go at them. Only worth chasing further if a file you actually care about is in the list below."
    }
    elseif ($adjRatio -ge 0.10 -and ($longest -ge 4 -or $runs -ge 3)) {
        $r.Verdict = 'DAMAGE'
        $r.Detail = "$runs runs of consecutive bad sectors (longest $longest). Consecutive runs mean physical damage - a scratch, rot or delamination. A different drive is genuinely worth trying."
    }
    else {
        $r.Verdict = 'UNCERTAIN'
        $r.Detail = "$n bad sectors, $adj consecutive pairs, spread over $($r.Band). Could be either; try a second drive and compare."
    }
    return $r
}

# ---------------------------------------------------- physical damage map ---
# Data density on a disc is constant, so an LBA maps straight to a physical
# radius: LBA is proportional to (r^2 - r0^2). That turns the bad-sector list
# into a statement about WHERE on the disc the damage lives. The SPACING of
# the bad runs tells the shape: hits repeating once per revolution are a
# scratch arc crossing the tracks; one long unbroken run lies along the track.
function Get-DamageGeometry {
    param([int[]]$BadLbas, [string]$Media = '', [long]$TotalSectors, [bool]$WholeDisc = $true,
          [bool]$Protected = $false, [bool]$Capped = $false)
    $res = [pscustomobject]@{ Ok = $false; Lines = @() }
    if (-not $BadLbas -or $BadLbas.Count -lt 3 -or $TotalSectors -le 0) { return $res }

    $sorted = @([int[]]$BadLbas | Sort-Object)
    # Trailing unread sectors mean "disc declares more than was written" - not
    # surface damage. Only strip them when the analysed image really ends at
    # the disc's end: on a mixed-mode CD the data track ends MID-DISC, and a
    # scratch touching its last sector is real damage.
    if ($WholeDisc) {
        $n = $sorted.Count
        $expect = $TotalSectors - 1
        while ($n -gt 0 -and $sorted[$n - 1] -eq $expect) { $n--; $expect-- }
        if ($n -lt 3) { return $res }
        $sorted = @($sorted[0..($n - 1)])
    }

    # Format geometry: data-area radii (mm), sectors at full single-layer
    # capacity, and the physical length of one sector along the track (mm).
    # Trust the caller's media type when it has one; the size heuristic is a
    # last resort (a lightly-filled BD is indistinguishable from a DVD by
    # sector count alone). Dual-layer discs fold LBAs back across layers,
    # so their geometry is ambiguous and honestly skipped.
    # When the geometry cannot be computed honestly, SAY WHY instead of going
    # silent - a missing map must never look like a stale report.
    $unmappable = {
        param([string]$Why)
        $res.Lines += ('location   : not mappable - ' + $Why)
        $res.Ok = $true
        return $res
    }
    $r0 = 25.0; $r1 = 58.0; $full = 360000.0; $secLen = 15.0
    if ($Media -eq 'CD') {
        if ($TotalSectors -gt 400000) { return (& $unmappable 'image larger than any single CD layout') }
    } elseif ($Media -eq 'DVD') {
        if ($TotalSectors -gt 2298496) { return (& $unmappable 'dual-layer disc; sector numbers fold across the two layers') }
        $r0 = 24.0; $full = 2298496.0; $secLen = 5.15
    } elseif ($Media -eq 'BD') {
        if ($TotalSectors -gt 12219392) { return (& $unmappable 'multi-layer disc; sector numbers fold across the layers') }
        $r0 = 24.0; $full = 12219392.0; $secLen = 2.24
    } else {
        if ($TotalSectors -le 2298496) { $r0 = 24.0; $full = 2298496.0; $secLen = 5.15 }
        elseif ($TotalSectors -gt 4200000 -and $TotalSectors -le 12219392) { $r0 = 24.0; $full = 12219392.0; $secLen = 2.24 }
        else { return (& $unmappable 'dual-layer disc; sector numbers fold across the two layers') }
    }

    # Overburned/edge LBAs clamp to the rim rather than extrapolating past it.
    $rOf = { param([double]$l)
        $f = $l / $full
        if ($f -gt 1.0) { $f = 1.0 }
        [math]::Sqrt($r0 * $r0 + $f * ($r1 * $r1 - $r0 * $r0))
    }
    $ra = & $rOf ([double]$sorted[0])
    $rb = & $rOf ([double]$sorted[$sorted.Count - 1])

    # Group into consecutive runs; the gaps between run starts carry the shape.
    $runStarts = New-Object 'System.Collections.Generic.List[double]'
    $runLens   = New-Object 'System.Collections.Generic.List[int]'
    $prev = [long]-10; $len = 0
    foreach ($l in $sorted) {
        if ($l -eq ($prev + 1)) { $len++ }
        else { if ($len -gt 0) { [void]$runLens.Add($len) }; [void]$runStarts.Add([double]$l); $len = 1 }
        $prev = $l
    }
    [void]$runLens.Add($len)
    $maxRun = 0
    foreach ($rl in $runLens) { if ($rl -gt $maxRun) { $maxRun = $rl } }
    $rMid = & $rOf (($sorted[0] + $sorted[$sorted.Count - 1]) / 2.0)
    $rev = (2.0 * [math]::PI * $rMid) / $secLen    # sectors per revolution here

    # Arc detection: hits spaced about one revolution apart. A run longer than
    # a revolution means along-the-track damage, which must never be reported
    # as "just an arc" - the two shapes are judged independently.
    $isArc = $false; $arcMm = 0.0
    if ($runStarts.Count -ge 6 -and $maxRun -lt $rev) {
        $gaps = New-Object 'System.Collections.Generic.List[double]'
        for ($i = 1; $i -lt $runStarts.Count; $i++) { [void]$gaps.Add($runStarts[$i] - $runStarts[$i - 1]) }
        $ga = $gaps.ToArray()
        [Array]::Sort($ga)
        $median = $ga[[int]($ga.Length / 2)]
        if ($median -ge ($rev * 0.6) -and $median -le ($rev * 1.6)) {
            $isArc = $true
            $la = $runLens.ToArray()
            [Array]::Sort($la)
            $arcMm = [math]::Round($la[[int]($la.Length / 2)] * $secLen, 1)
        }
    }

    $W = 44
    $p1 = [int][math]::Floor(($ra - $r0) / ($r1 - $r0) * ($W - 1))
    $p2 = [int][math]::Ceiling(($rb - $r0) / ($r1 - $r0) * ($W - 1))
    if ($p1 -lt 0) { $p1 = 0 }; if ($p1 -ge $W) { $p1 = $W - 1 }
    if ($p2 -ge $W) { $p2 = $W - 1 }; if ($p2 -lt $p1) { $p2 = $p1 }
    $bar = ''
    for ($i = 0; $i -lt $W; $i++) { if ($i -ge $p1 -and $i -le $p2) { $bar += '#' } else { $bar += '.' } }
    $edge = 'mid-disc'
    if ($rb -gt 52) { $edge = 'near the outer edge' } elseif ($ra -lt 30) { $edge = 'near the hub' }

    $res.Lines += ('location   : bad sectors sit at radius {0:N1} - {1:N1} mm ({2})' -f $ra, $rb, $edge)
    $res.Lines += ('             hub [' + $bar + '] edge')
    if ($Capped) {
        $res.Lines += '             (damage list hit its cap - the true extent is AT LEAST this;'
        $res.Lines += '             treat the outer bound as a minimum)'
    }
    if ($isArc) {
        if ($Protected) {
            # A protection ring's sectors also land about once per revolution
            # along the spiral - do NOT tell anyone to polish a pressed ring.
            $res.Lines += '             the sectors land about once per revolution along the spiral -'
            $res.Lines += '             consistent with a pressed protection ring, not a scratch.'
        } else {
            $res.Lines += '             the hits repeat about once per disc revolution: a scratch'
            $res.Lines += ('             ARC crossing the tracks, roughly ' + $arcMm + ' mm of it per turn.')
            $res.Lines += '             Arc scratches polish out well, and a different drive'
            $res.Lines += '             (RESCUE.bat) usually recovers much of this.'
        }
    }
    if ($maxRun -ge 500) {
        $res.Lines += '             one long unbroken stretch: damage running ALONG the track'
        $res.Lines += '             (a deep gouge, a rot patch, or an unfinished read).'
    }
    $res.Ok = $true
    return $res
}

# Sort SCSI errors by WHO failed: MEDIUM = the disc surface, HARDWARE = the
# drive itself (resets, USB power). The distinction decides everything about
# what to do next, so it should never be a judgment call.
function Get-ScsiErrorProfile {
    param([string]$LogText)
    $res = [pscustomobject]@{ Total = 0; Medium = 0; Hardware = 0; Other = 0 }
    if (-not $LogText) { return $res }
    # SK is optional: BUSY / RESERVATION CONFLICT statuses carry no sense key
    # but are drive-side trouble and must still be counted.
    foreach ($m in [regex]::Matches($LogText, '(?i)SCSI error \(SC:\s*([^,)]+)(?:,\s*SK:\s*([^,)]+))?')) {
        $res.Total++
        $sc = $m.Groups[1].Value.Trim().ToUpper()
        $sk = ''
        if ($m.Groups[2].Success) { $sk = $m.Groups[2].Value.Trim().ToUpper() }
        if ($sk -like '*MEDIUM*') { $res.Medium++ }
        elseif ($sk -like '*HARDWARE*' -or (-not $sk -and ($sc -like '*BUSY*' -or $sc -like '*RESERVATION*'))) { $res.Hardware++ }
        else { $res.Other++ }
    }
    return $res
}

# ------------------------------------------------------------- the analysis --
function Get-DiscAnalysis {
    param([string]$Out, [string]$Name, [string]$Family, [string]$Media = '')
    $a = [pscustomobject]@{
        Ok=$false; Family=$Family; Sectors=0; Mode1=0; Mode2=0
        EdcBad=0; Filler=0; SilentBad=0; Verified=$false; IsAudio=$false
        NoSync=0; NoSyncFrom=-1; FilesInNoSync=0; NoSyncRunFrom=-1; NoSyncRunLen=0
        OffsetShiftFixed=$false; TrailingUnread=0; Unread=0
        IsoLabel=''; Joliet=''; FileCount=0; DirCount=0; Mastered=''
        DvdVideo=$false; TitleSets=0; Geometry=$null; Files=@()
        DeclaredSectors=[long]0; Partial=$false; BadLbasCapped=$false
        Mac=$null; Hybrid=$false; Protection=@()
        Pattern=$null; AffectedFiles=@(); BadLbas=@()
    }
    if (-not (Initialize-Analyzer)) { return $a }

    $bin = Join-Path $Out ($Name + '.bin')
    $iso = Join-Path $Out ($Name + '.iso')
    $secSize = 2352; $dataOff = 16; $img = $bin

    # What does the cue say this disc is? Multi-track dumps are split into
    # 'Name (Track NN).bin' files, and audio tracks have no sync or EDC.
    $cue = Join-Path $Out ($Name + '.cue')
    $cueTracks = @()
    if (Test-Path -LiteralPath $cue) {
        $curFile = ''
        foreach ($ln in (Get-Content -LiteralPath $cue -Encoding UTF8 -ErrorAction SilentlyContinue)) {
            if ($ln -match '^\s*FILE\s+"([^"]+)"') { $curFile = $Matches[1] }
            elseif ($ln -match '^\s*TRACK\s+(\d+)\s+(\S+)') {
                $cueTracks += [pscustomobject]@{ File = $curFile; Mode = $Matches[2].ToUpper() }
            }
        }
    }

    if ($cueTracks.Count -gt 0 -and -not @($cueTracks | Where-Object { $_.Mode -like 'MODE*' })) {
        # Pure audio: PCM has no sync pattern and no EDC. Scanning it would
        # report every sector as structureless noise on a perfectly good disc.
        $a.IsAudio = $true
        try {
            $sum = [long]0
            $seenF = @{}
            foreach ($t in $cueTracks) {
                if (-not $t.File -or $seenF.ContainsKey($t.File)) { continue }
                $seenF[$t.File] = $true
                $tf = Join-Path $Out $t.File
                if (Test-Path -LiteralPath $tf) { $sum += [long](Get-Item -LiteralPath $tf).Length }
            }
            $a.Sectors = [long][math]::Floor($sum / 2352)
        } catch { }
        $a.Ok = $true
        return $a
    }

    $partTrack = $false
    if (-not (Test-Path -LiteralPath $bin)) {
        # Multi-track dump: analyse the data track, provided it is the FIRST
        # file in the cue - then its sectors start at LBA 0 and every extent in
        # the filesystem lines up. Data-then-audio is how mixed-mode CDs (games
        # with CD music) are laid out, so this covers them.
        $dataTrack = ''
        if ($cueTracks.Count -gt 0 -and $cueTracks[0].Mode -like 'MODE*' -and $cueTracks[0].File) {
            $cand = Join-Path $Out $cueTracks[0].File
            if (Test-Path -LiteralPath $cand) { $dataTrack = $cand }
        }
        if ($dataTrack) { $img = $dataTrack; $partTrack = $true }
        elseif (Test-Path -LiteralPath $iso) { $img = $iso; $secSize = 2048; $dataOff = 0 }
        else { return $a }
    }

    if ($secSize -eq 2352) {
        $list = New-Object 'System.Collections.Generic.List[int]'
        $unread = New-Object 'System.Collections.Generic.List[int]'
        $r = [CdCheck]::ScanBin($img, $list, $unread, 200000)
        $a.Sectors=$r[0]; $a.Mode1=$r[1]; $a.EdcBad=$r[2]; $a.Filler=$r[3]; $a.Mode2=$r[4]; $a.SilentBad=$r[5]
        $a.NoSync=$r[6]; $a.NoSyncFrom=$r[7]; $a.NoSyncRunFrom=$r[8]; $a.NoSyncRunLen=$r[9]
        # Unread must be the UNCAPPED filler counter, not the capped list length
        # - the two must never disagree in the same report.
        $a.Unread = $r[3]
        # Damage comes in two flavours: sectors that read but fail the EDC
        # (silent corruption, or SafeDisc doing it on purpose) and sectors that
        # were never read at all. The verdict and the files-hit list need both -
        # counting only the first kind made a scratched disc look CLEAN.
        $merged = New-Object 'System.Collections.Generic.List[int]'
        $merged.AddRange($list); $merged.AddRange($unread); $merged.Sort()
        $a.BadLbas = $merged.ToArray()
        # capped = the uncapped counters know of more sectors than the lists hold
        $a.BadLbasCapped = (([long]$a.Unread + $a.EdcBad) -gt $a.BadLbas.Count)
        $a.Verified = ($r[5] -eq 0 -and $r[6] -eq 0)
    } else {
        $a.Sectors = [long][math]::Floor((Get-Item -LiteralPath $img).Length / 2048)
        $a.Verified = $true   # no per-sector checksum exists on DVD/BD images
        # The .state map still knows exactly which sectors failed, so DVDs and
        # BDs get the same verdict / files-hit / geometry analysis as CDs.
        # The unit must be DERIVED, not assumed: a CD-format state kept next to
        # a convenience .iso is 588 bytes per sector, not 1.
        $stPath = Join-Path $Out ($Name + '.state')
        if ((Test-Path -LiteralPath $stPath) -and (Initialize-StateScanner)) {
            try {
                $u = Get-StateUnit -Out $Out -Name $Name -StatePath $stPath
                $a.BadLbas = [int[]]([RdState]::ListBad($stPath, $u, 200000))
                # uncapped sector count from a full scan; the capped list is
                # only for the verdict / files-hit / geometry machinery
                $a.Unread = ([RdState]::Scan($stPath, $u))[2]
                $a.BadLbasCapped = ([long]$a.Unread -gt $a.BadLbas.Count)
            } catch { }
        }
    }

    $logRaw = ''
    try {
        $lg = Join-Path $Out ($Name + '.log')
        if (Test-Path -LiteralPath $lg) {
            $logRaw = Get-Content -LiteralPath $lg -Raw -Encoding UTF8 -ErrorAction Stop
            if ($logRaw -match '(?i)offset shift correction applied') { $a.OffsetShiftFixed = $true }
        }
    } catch { }

    $rd = New-SectorReader -Path $img -SectorSize $secSize -DataOffset $dataOff
    try {
        $tree = Read-IsoTree -Reader $rd
        if ($tree.Ok) {
            $a.IsoLabel = $tree.Label
            $a.Joliet   = $tree.Joliet
            $a.FileCount= $tree.Files.Count
            $a.DirCount = $tree.Dirs
            $a.Mastered = $tree.Created
            $a.Files    = $tree.Files
            $a.Protection = @(Get-ProtectionFromFiles $tree.Files)
            # DVD-Video discs carry a fixed VIDEO_TS structure - recognise it
            # and count the title sets so the report says what this IS.
            foreach ($f in $tree.Files) {
                if ($f.Path -match '(?i)^VIDEO_TS\\VIDEO_TS\.IFO$') { $a.DvdVideo = $true }
                if ($f.Path -match '(?i)^VIDEO_TS\\VTS_\d+_0\.IFO$') { $a.TitleSets++ }
            }
        }
        if ($secSize -eq 2352) {
            $a.Mac = Get-MacVolume -Reader $rd -TotalSectors ([int]$a.Sectors)
            if ($a.Mac.Present -and $tree.Ok) { $a.Hybrid = $true }
        }
        # which actual files do the bad sectors land in? BadLbas is sorted, so
        # count the overlap of each file's extent with a binary-search range
        # instead of probing every sector of every file - the old way was
        # O(total sectors of every file) in interpreted PowerShell.
        if ($a.BadLbas.Count -gt 0 -and $tree.Ok) {
            $badArr = [int[]]$a.BadLbas
            $hitList = New-Object System.Collections.ArrayList
            foreach ($f in $tree.Files) {
                if ($f.Size -le 0) { continue }
                if ($f.Lba -lt 0 -or $f.Lba -ge $a.Sectors) { continue }
                $n = [int][math]::Ceiling($f.Size / 2048.0)
                if (($f.Lba + $n) -gt $a.Sectors) { $n = [int]($a.Sectors - $f.Lba) }
                if ($n -le 0) { continue }
                $lo = [Array]::BinarySearch($badArr, [int]$f.Lba)
                if ($lo -lt 0) { $lo = -($lo + 1) }
                $hi = [Array]::BinarySearch($badArr, [int]($f.Lba + $n))
                if ($hi -lt 0) { $hi = -($hi + 1) }
                $c = $hi - $lo
                if ($c -gt 0) { [void]$hitList.Add([pscustomobject]@{ Path=$f.Path; Bad=$c; Sectors=$n }) }
            }
            $a.AffectedFiles = @($hitList.ToArray() | Sort-Object Bad -Descending)
        }
        if ($a.NoSync -gt 0 -and $tree.Ok -and $a.NoSyncRunFrom -ge 0 -and $a.NoSyncRunLen -gt 0) {
            $lo = $a.NoSyncRunFrom
            $hi = $a.NoSyncRunFrom + $a.NoSyncRunLen - 1
            $a.FilesInNoSync = @($tree.Files | Where-Object {
                $end = $_.Lba + [int][math]::Ceiling($_.Size / 2048.0) - 1
                ($_.Lba -le $hi) -and ($end -ge $lo)
            }).Count
        }
    } finally { $rd.FS.Dispose() }

    # ---- partial-dump detection ----
    # An interrupted rip leaves an image SHORTER than the disc says it should
    # be. Two independent declarations of the true size: the filesystem's own
    # volume-space field, and the READ_CAPACITY figure redumper logged while
    # the disc was still in the drive. (For CDs only the filesystem figure is
    # used - READ_CAPACITY covers the whole disc, not just the data track this
    # analysis looks at.)
    $declared = [long]0
    if ($tree.Ok -and $tree.VolSize -gt 0) { $declared = [long]$tree.VolSize }
    if ($Family -ne 'CD' -and $logRaw) {
        # LAST match only: the log accumulates across sessions, and an
        # [O] Overwrite with a SMALLER disc under the same name must not be
        # branded INCOMPLETE forever by the old disc's larger capacity.
        $mc = [regex]::Matches($logRaw, 'sectors count \(READ_CAPACITY\):\s*(\d+)')
        if ($mc.Count -gt 0) {
            $v = [long]$mc[$mc.Count - 1].Groups[1].Value
            if ($v -gt $declared) { $declared = $v }
        }
    }
    $a.DeclaredSectors = $declared
    if ($declared -gt 0 -and $a.Sectors -gt 0 -and $a.Sectors -lt $declared) { $a.Partial = $true }

    $unalloc = ($a.BadLbas.Count -gt 0 -and $a.AffectedFiles.Count -eq 0 -and $a.FileCount -gt 0)
    $a.TrailingUnread = 0
    $a.Pattern = Get-ErrorPattern -BadLbas $a.BadLbas -TotalSectors ([int]$a.Sectors) `
                                  -ProtectionFound ($a.Protection.Count -gt 0) -Unallocated $unalloc
    if ($a.Pattern) { $a.TrailingUnread = $a.Pattern.Trailing }
    # The geometry map is only honest when the media type is right and the
    # dump is complete: what the scanner actually read decides CD-ness, the
    # caller's media detection decides DVD vs BD, and a partial dump's damage
    # map is a half-truth that must not be drawn as if it were the whole disc.
    if ($a.BadLbas.Count -ge 3 -and -not $a.Partial) {
        $geoMedia = $Media
        if ($secSize -eq 2352) { $geoMedia = 'CD' }
        $isProt = [bool]($a.Pattern -and ($a.Pattern.Verdict -like '*PROTECTION*'))
        $a.Geometry = Get-DamageGeometry -BadLbas $a.BadLbas -Media $geoMedia `
                                         -TotalSectors $a.Sectors -WholeDisc (-not $partTrack) `
                                         -Protected $isProt -Capped $a.BadLbasCapped
    }
    $a.Ok = $true
    return $a
}

# Everything the filesystem walk learned, written next to the dump: the full
# file list is how future-you answers "which disc had X on it?" without
# mounting anything.
function Write-ContentsManifest {
    param($A, [string]$Out)
    if (-not $A -or -not $A.Ok -or -not $A.Files -or $A.Files.Count -eq 0) { return $null }
    # A partial dump's file walk silently misses everything past the cut - a
    # confident, wrong manifest is worse than none. Finish the dump first.
    if ($A.Partial) { return $null }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('CONTENTS - ' + (Split-Path $Out -Leaf))
    $lbl = $A.Joliet; if (-not $lbl) { $lbl = $A.IsoLabel }
    if ($lbl)        { [void]$sb.AppendLine('volume   : ' + $lbl) }
    if ($A.Mastered) { [void]$sb.AppendLine('mastered : ' + $A.Mastered) }
    [void]$sb.AppendLine(('files    : {0} in {1} folders' -f $A.FileCount, $A.DirCount))
    if ($A.DvdVideo) { [void]$sb.AppendLine('type     : DVD-Video (' + $A.TitleSets + ' title sets)') }
    [void]$sb.AppendLine(('-' * 64))
    foreach ($f in ($A.Files | Sort-Object Path)) {
        [void]$sb.AppendLine(('{0,12}  {1}' -f $f.Size, $f.Path))
    }
    $p = Join-Path $Out '_CONTENTS.txt'
    Write-Utf8 -Path $p -Text $sb.ToString()
    return $p
}

function Show-Analysis {
    param($A)
    if (-not $A -or -not $A.Ok) { return }
    Write-Host ''
    Write-Host '  --- what this disc actually is ------------------------------------' -ForegroundColor DarkCyan
    if ($A.IsAudio) {
        Write-Host '   audio disc : audio tracks carry no per-sector checksums to verify.' -ForegroundColor Gray
        Write-Host '                The .state map and the read-back compare are the evidence.' -ForegroundColor Gray
    }
    if ($A.Partial) {
        $missing = $A.DeclaredSectors - $A.Sectors
        $pct = [math]::Round(100.0 * $missing / $A.DeclaredSectors, 1)
        Write-Host ('   *** PARTIAL DUMP: ' + $A.Sectors + ' of ' + $A.DeclaredSectors + ' declared sectors ***') -ForegroundColor Red
        Write-Host ('   ' + $missing + ' sectors (' + $pct + '%) were never read - the rip was interrupted.') -ForegroundColor Red
        Write-Host '   Re-insert this disc, run RIP.bat with the same name, choose [C] Continue.' -ForegroundColor Yellow
    }
    if ($A.IsoLabel -or $A.Joliet) {
        $lbl = $A.Joliet; if (-not $lbl) { $lbl = $A.IsoLabel }
        Write-Host ("   filesystem : ISO9660" + $(if ($A.Joliet) { ' + Joliet' } else { '' }) + "  '" + $lbl + "'") -ForegroundColor Gray
        Write-Host ("   contents   : " + $A.FileCount + ' files in ' + $A.DirCount + ' folders') -ForegroundColor Gray
    }
    if ($A.Mastered) {
        Write-Host ("   mastered   : " + $A.Mastered + '  (from the disc''s own volume header)') -ForegroundColor Gray
    }
    if ($A.DvdVideo) {
        Write-Host ("   DVD-Video  : " + $A.TitleSets + ' title set(s) in VIDEO_TS') -ForegroundColor Gray
    }
    if ($A.Hybrid) {
        Write-Host ("   HYBRID DISC: also carries a Mac " + $A.Mac.Kind + " volume '" + $A.Mac.Name + "'  " + $A.Mac.SizeMB + ' MB') -ForegroundColor Cyan
        Write-Host ("                Mac volume at LBA " + $A.Mac.MdbLba + ', Apple partition map: ' + $A.Mac.Apm) -ForegroundColor Gray
    }
    if ($A.Protection.Count -gt 0) {
        Write-Host ("   protection : " + ($A.Protection -join ', ')) -ForegroundColor Yellow
    }
    if ($A.Sectors -gt 0 -and $A.Mode1 -gt 0) {
        if ($A.Verified) {
            Write-Host ("   integrity  : all " + ($A.Mode1 - $A.EdcBad) + " readable sectors pass their own EDC checksum") -ForegroundColor Green
        } elseif ($A.SilentBad -gt 0) {
            Write-Host ("   integrity  : " + $A.SilentBad + ' sectors read but FAILED their checksum - silent corruption') -ForegroundColor Red
        } else {
            Write-Host ("   integrity  : the " + ($A.Mode1 - $A.EdcBad) + ' real sectors pass their checksum') -ForegroundColor Gray
        }
    }
    $dtc = Get-DamageTotalLine $A
    if ($dtc) { Write-Host ('   ' + $dtc) -ForegroundColor Yellow }
    if ($A.NoSync -gt 0) {
        Write-Host ''
        Write-Host ('   *** ' + $A.NoSync + ' sectors contain NO CD SECTOR STRUCTURE AT ALL ***') -ForegroundColor Red
        Write-Host ('   The drive returned noise rather than data there: no sync pattern, no') -ForegroundColor Red
        Write-Host ('   header, no checksum. Nothing to be damaged, because nothing was read.') -ForegroundColor Red
        if ($A.NoSyncRunLen -gt 0) {
            Write-Host ('   first stray one at LBA ' + $A.NoSyncFrom + '; the largest unbroken run is ' +
                        $A.NoSyncRunLen + ' sectors from LBA ' + $A.NoSyncRunFrom + '.') -ForegroundColor Red
        }
        if ($A.FilesInNoSync -gt 0) {
            Write-Host ('   ' + $A.FilesInNoSync + ' of the ' + $A.FileCount + ' files on this disc live in that region.') -ForegroundColor Red
        }
        if ($A.OffsetShiftFixed) {
            Write-Host '   The write-offset correction WAS already applied to this disc, and this' -ForegroundColor Yellow
            Write-Host '   region still would not resolve. On a protected disc that is usually' -ForegroundColor Yellow
            Write-Host '   deliberate. Check "files hit" below - if no files are affected, there' -ForegroundColor Yellow
            Write-Host '   is nothing here to fix and the dump is fine as it stands.' -ForegroundColor Yellow
        } else {
            Write-Host '   Most likely causes, in order: the disc changes its write offset' -ForegroundColor Yellow
            Write-Host '   partway through (the log would say "offset shift detected" - the' -ForegroundColor Yellow
            Write-Host '   script applies the correction automatically when it sees it); the' -ForegroundColor Yellow
            Write-Host '   disc is dirty; or the drive gave up and returned noise. Clean it and' -ForegroundColor Yellow
            Write-Host '   re-rip before blaming the hardware.' -ForegroundColor Yellow
        }
    }
    if ($A.TrailingUnread -gt 0) {
        Write-Host ("   tail       : the last " + $A.TrailingUnread + ' sectors of the disc were never read.') -ForegroundColor Gray
        Write-Host '                Normal - discs routinely declare more space than was written.' -ForegroundColor Gray
    }
    if ($A.Pattern -and $A.Pattern.Verdict -ne 'CLEAN') {
        $col = 'Yellow'
        if ($A.Pattern.Verdict -like '*PROTECTION*') { $col = 'Cyan' }
        if ($A.Pattern.Verdict -eq 'DAMAGE') { $col = 'Red' }
        Write-Host ("   verdict    : " + $A.Pattern.Verdict) -ForegroundColor $col
        foreach ($ln in (Split-Text $A.Pattern.Detail 66)) { Write-Host ('                ' + $ln) -ForegroundColor Gray }
        if ($A.AffectedFiles.Count -gt 0) {
            Write-Host ("   files hit  : " + $A.AffectedFiles.Count + ' of ' + $A.FileCount) -ForegroundColor Yellow
            foreach ($f in ($A.AffectedFiles | Select-Object -First 8)) {
                Write-Host ('                ' + $f.Path + '  (' + $f.Bad + '/' + $f.Sectors + ' sectors)') -ForegroundColor Gray
            }
        } elseif ($A.FileCount -gt 0) {
            Write-Host ("   files hit  : NONE - all " + $A.FileCount + ' files are complete') -ForegroundColor Green
        }
    }
    if ($A.Geometry -and $A.Geometry.Ok) {
        foreach ($gl in $A.Geometry.Lines) { Write-Host ('   ' + $gl) -ForegroundColor Cyan }
    }
    Write-Host '  -------------------------------------------------------------------' -ForegroundColor DarkCyan
}

function Split-Text {
    param([string]$Text, [int]$Width)
    $out = @(); $line = ''
    foreach ($w in ($Text -split '\s+')) {
        if (-not $w) { continue }
        if (($line + ' ' + $w).Trim().Length -gt $Width) { $out += $line.Trim(); $line = $w }
        else { $line = ($line + ' ' + $w) }
    }
    if ($line.Trim()) { $out += $line.Trim() }
    return $out
}

# One status rule for every mode, so Archive, Rescue and Finish can never
# disagree about what the same dump is called.
function Get-DumpStatus {
    param([string]$Family, $Fin, $Analysis, [long]$BadIso = 0)
    $status = 'PERFECT'
    if ($Family -eq 'CD') {
        if ($Fin.Split -ne 'clean') {
            $status = 'ERRORS REMAIN'
            if ($Analysis -and $Analysis.Ok -and $Analysis.Pattern) {
                switch ($Analysis.Pattern.Verdict) {
                    'PROTECTION'        { $status = 'PROTECTED (as pressed)' }
                    'LIKELY PROTECTION' { $status = 'PROTECTED (as pressed)' }
                    'PREGAP'            { $status = 'COMPLETE except LBA 0' }
                    'TRAILING ONLY'     { $status = 'COMPLETE (trailing only)' }
                }
            }
        } elseif ($Analysis -and $Analysis.Ok -and -not $Analysis.IsAudio -and $Analysis.Mode1 -gt 0 -and
                  ($Analysis.SilentBad -gt 0 -or $Analysis.NoSync -gt 0)) {
            # The split was clean, yet sectors that READ fine fail the checksum
            # pressed onto the disc. SafeDisc does that on purpose; anything
            # else is silent corruption - the one fault a clean read hides.
            if ($Analysis.Pattern -and ($Analysis.Pattern.Verdict -like '*PROTECTION*')) {
                $status = 'PROTECTED (as pressed)'
            } else {
                $status = 'SUSPECT (silent corruption)'
            }
        }
    } else {
        # The DVD/BD verdict machinery knows things the raw bad count cannot:
        # trailing "declared but never written" sectors are not damage, and a
        # deliberately unreadable ring (ARccOS-style) is the disc as pressed.
        $badReal = $BadIso
        if ($Analysis -and $Analysis.Ok -and $Analysis.Pattern) {
            $v = $Analysis.Pattern.Verdict
            if ($v -eq 'TRAILING ONLY') {
                # same fact, same status as the CD branch - never 'PERFECT'
                # above a report line that lists bad sectors
                if ($badReal -gt 0) { $status = 'COMPLETE (trailing only)' }
                $badReal = 0
            }
            elseif (($v -eq 'PROTECTION' -or $v -eq 'LIKELY PROTECTION') -and $badReal -gt 0) {
                $status = 'PROTECTED (as pressed)'
                $badReal = 0
            }
        }
        if ($badReal -gt 0) { $status = 'ERRORS REMAIN' }
    }
    # An interrupted dump outranks every other verdict - a truncated image can
    # even scan "clean" because the missing sectors are not in any map.
    if ($Analysis -and $Analysis.Ok -and $Analysis.Partial) { $status = 'INCOMPLETE (dump interrupted)' }
    if ($Fin.Split -eq 'FAILED') { $status = 'FAILED' }
    return $status
}

# The proof sections of a report - hash check, read-back agreement, mountable
# copy, SCSI mix - can only be produced by a real rip with the disc in the
# drive. When Finish/Rescue rewrite the paperwork they must CARRY these
# forward; erasing evidence is the one thing this archive never does.
function Get-ReportProofBlocks {
    param([string]$Folder)
    $blocks = @{}
    try {
        $rp = Join-Path $Folder '_REPORT.txt'
        if (-not (Test-Path -LiteralPath $rp)) { return $blocks }
        $cur = ''; $buf = @()
        foreach ($l in (Get-Content -LiteralPath $rp -Encoding UTF8)) {
            if ($l -match '^ (MOUNTABLE COPY|ARCHIVE CHECK|READ-BACK|SCSI ERRORS)') {
                if ($cur) { $blocks[$cur] = $buf }
                $cur = $Matches[1]; $buf = @($l)
            } elseif ($cur) {
                if ($l -match '^\s{3,}\S') {
                    if ($l -notmatch '\[carried forward') { $buf += $l }
                } else {
                    $blocks[$cur] = $buf; $cur = ''; $buf = @()
                }
            }
        }
        if ($cur) { $blocks[$cur] = $buf }
    } catch { }
    return $blocks
}

# Forensic identity check: a dump folder's accumulated .log must describe
# exactly ONE disc across every session ever run in it - the log survives
# even --overwrite redumps, so two identities in one log prove a DIFFERENT
# disc was dumped under this name at some point. Three independent signals:
# ISO9660 volume labels, READ_CAPACITY figures, and CD lead-out positions.
function Test-LogIdentity {
    param([string]$Folder)
    $res = [pscustomobject]@{ Checked = $false; Sessions = 0; Flags = @() }
    try {
        $log = Get-ChildItem -LiteralPath $Folder -Filter '*.log' -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $log) { return $res }
        $t = [IO.File]::ReadAllText($log.FullName, (New-Object System.Text.UTF8Encoding($false)))
        $res.Checked = $true
        $res.Sessions = ([regex]::Matches($t, '(?m)^=== \d{4}-\d\d-\d\d ')).Count
        $vols  = @([regex]::Matches($t, '(?m)^volume identifier: (.+)$') |
                   ForEach-Object { $_.Groups[1].Value.Trim() } | Sort-Object -Unique)
        $caps  = @([regex]::Matches($t, 'sectors count \(READ_CAPACITY\): (\d+)') |
                   ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
        # lead-out only: the index line that directly follows a 'track A' line
        $leads = @([regex]::Matches($t, '(?m)^track A \{[^\r\n]*\r?\nindex 01 \{ LBA:\s+(\d+)') |
                   ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
        if ($vols.Count  -gt 1) { $res.Flags += ('more than one volume label in this log: ' + ($vols -join '  /  ')) }
        if ($caps.Count  -gt 1) { $res.Flags += ('more than one disc capacity in this log: ' + ($caps -join '  /  ')) }
        if ($leads.Count -gt 1) { $res.Flags += ('more than one CD lead-out position in this log: ' + ($leads -join '  /  ')) }
    } catch { }
    return $res
}

# Is this dump being worked on RIGHT NOW? Requires both signals at once:
# redumper is running, and the folder's working files (not the paperwork)
# were written in the last 15 minutes. Used by the index and every picker so
# a live rip is never presented as a finished - or selectable - dump.
function Test-DumpActive {
    param([string]$Folder)
    try {
        if (@(Get-Process redumper -ErrorAction SilentlyContinue).Count -eq 0) { return $false }
        $work = Get-ChildItem -LiteralPath $Folder -Recurse -File -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -ne '_REPORT.txt' -and $_.Name -ne '_CONTENTS.txt' } |
                Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($work -and ((Get-Date) - $work.LastWriteTime).TotalMinutes -lt 15) { return $true }
    } catch { }
    return $false
}

# The stored report knows whether an ISO-family dump was a DVD or a BD -
# Resolve-DumpFamily alone cannot tell, and Rescue/Finish have no disc to ask.
function Get-ReportMedia {
    param([string]$Folder)
    try {
        $rp = Join-Path $Folder '_REPORT.txt'
        if (Test-Path -LiteralPath $rp) {
            foreach ($l in (Get-Content -LiteralPath $rp -Encoding UTF8)) {
                if ($l -match '^\s*media\s*:\s*(\S+)') { return $Matches[1] }
            }
        }
    } catch { }
    return ''
}

# ONE damage sentence, used verbatim by the report, the console analysis and
# (via parsing) the index - no surface can disagree with another.
function Get-DamageTotalLine {
    param($A)
    if (-not $A -or -not $A.Ok) { return $null }
    $total = [long]$A.Unread + $A.SilentBad + $A.NoSync
    if ($total -le 0) { return $null }
    $s = 'damage total : ' + $total + ' sectors (' + $A.Unread + ' unreadable, ' +
         $A.SilentBad + ' failing checksums, ' + $A.NoSync + ' no structure)'
    if ($A.Pattern -and $A.Pattern.Trailing -gt 0) {
        $s += '; ' + $A.Pattern.Trailing + ' of the unreadable are the unreachable tail, not damage'
    }
    if ($A.BadLbasCapped) { $s += ' [detail list capped - totals above are the true counts]' }
    return $s
}

# =================================================================== report ==
function Write-DiscReport {
    param($R)
    $lines = @()
    $lines += '================================================================'
    $lines += ' DUMP REPORT - ' + $R.Name
    $lines += '================================================================'
    $lines += ' finished     : ' + $R.Finished
    $lines += ' status       : ' + $R.Status
    $lines += ' media        : ' + $R.Media + '  (dump family: ' + $R.Family + ')'
    $lines += ' drive        : ' + $R.Drive + '  ' + $R.DriveName
    $lines += ' redumper     : ' + $R.Build
    $lines += ' report rev   : 4'
    $lines += ' duration     : ' + $R.Duration
    $lines += ' refine passes: ' + $R.Passes
    $lines += ' split        : ' + $R.Split
    $lines += (' sectors flagged bad in .state : ' + $R.BadStart + ' -> ' + $R.BadEnd + ' (of ' + $R.SectorsTotal + ')' +
               $(if ($R.Family -eq 'CD') { '  [CD: data-track figures from the split; lead-in excluded]' } else { '' }))
    $lines += ''
    $A = $R.Analysis
    if ($A -and $A.Ok) {
        $lines += ' WHAT THIS DISC IS'
        if ($A.IsAudio) {
            $lines += '   audio disc   : audio tracks carry no per-sector checksums; the'
            $lines += '                  read-back comparison is the integrity evidence here.'
        }
        if ($A.Partial) {
            $missing = $A.DeclaredSectors - $A.Sectors
            $lines += ('   *** PARTIAL DUMP: image holds ' + $A.Sectors + ' of ' + $A.DeclaredSectors + ' declared sectors ***')
            $lines += ('   ' + $missing + ' sectors were never read - the rip was interrupted partway.')
            $lines += '   Re-insert the disc, run RIP.bat with the same name, choose [C] Continue.'
        }
        $lbl = $A.Joliet; if (-not $lbl) { $lbl = $A.IsoLabel }
        if ($lbl) {
            $fsn = 'ISO9660'; if ($A.Joliet) { $fsn = 'ISO9660 + Joliet' }
            $lines += ('   filesystem   : ' + $fsn + "  '" + $lbl + "'")
            $lines += ('   contents     : ' + $A.FileCount + ' files in ' + $A.DirCount + ' folders')
        }
        if ($A.Mastered) { $lines += ('   mastered     : ' + $A.Mastered + " (from the disc's volume header)") }
        if ($A.DvdVideo) { $lines += ('   DVD-Video    : ' + $A.TitleSets + ' title set(s) in VIDEO_TS') }
        if ($A.Hybrid) {
            $lines += ('   HYBRID       : also carries a Mac ' + $A.Mac.Kind + " volume '" + $A.Mac.Name + "'")
            $lines += ('                  ' + $A.Mac.SizeMB + ' MB, created ' + $A.Mac.Created)
            $lines += ('                  Mac volume starts at LBA ' + $A.Mac.MdbLba + ' (alt copy at ' + $A.Mac.AltMdbLba + ')')
            $lines += ('                  Apple partition map: ' + $A.Mac.Apm)
        }
        if ($A.Protection.Count -gt 0) {
            $lines += ('   protection   : ' + ($A.Protection -join ', '))
        }
        if ($A.NoSync -gt 0) {
            $lines += ('   *** ' + $A.NoSync + ' sectors contain no CD sector structure at all ***')
            $lines += ('   The drive returned noise there, not data: no sync pattern, no header,')
            $lines += ('   no checksum. First stray one at LBA ' + $A.NoSyncFrom + '; the solid region')
            $lines += ('   runs from LBA ' + $A.NoSyncRunFrom + ' for ' + $A.NoSyncRunLen + ' sectors.')
            if ($A.FilesInNoSync -gt 0) {
                $lines += ('   ' + $A.FilesInNoSync + ' of the ' + $A.FileCount + ' files on the disc are in that region.')
            }
            if ($A.OffsetShiftFixed) {
                $lines += '   The write-offset correction WAS applied and this region still does'
                $lines += '   not resolve. On a protected disc that is usually DELIBERATE - if no'
                $lines += '   important files above are affected, there is nothing here to fix.'
            } else {
                $lines += '   Likeliest causes: a write-offset shift partway through the disc (the'
                $lines += '   log will say "offset shift detected"; the correction is applied'
                $lines += '   automatically), dirt on the disc, or a drive returning noise.'
            }
        }
        if ($A.Mode1 -gt 0) {
            if ($A.Verified) {
                $lines += ('   INTEGRITY    : VERIFIED - all ' + ($A.Mode1 - $A.EdcBad) + ' readable sectors pass')
                $lines += ('                  the EDC checksum pressed onto the disc itself.')
            } else {
                $lines += ('   INTEGRITY    : ' + $A.SilentBad + ' sectors read but FAILED their own checksum.')
            }
            $lines += ('   filler       : ' + $A.Filler + ' sectors could not be read and hold 0x55')
        }
        $dt = Get-DamageTotalLine $A
        if ($dt) { $lines += ('   ' + $dt) }
        if ($A.TrailingUnread -gt 0) {
            $lines += ('   tail         : the last ' + $A.TrailingUnread + ' sectors of the disc were never read -')
            $lines += '                  normal; discs routinely declare more space than was written.'
        }
        if ($A.Pattern -and $A.Pattern.Verdict -ne 'CLEAN') {
            $lines += ('   verdict      : ' + $A.Pattern.Verdict)
            foreach ($ln in (Split-Text $A.Pattern.Detail 62)) { $lines += ('                  ' + $ln) }
            if ($A.AffectedFiles.Count -gt 0) {
                $lines += ('   files hit    : ' + $A.AffectedFiles.Count + ' of ' + $A.FileCount)
                foreach ($ff in ($A.AffectedFiles | Select-Object -First 25)) {
                    $lines += ('                  ' + $ff.Path + '  (' + $ff.Bad + '/' + $ff.Sectors + ' sectors)')
                }
            } elseif ($A.FileCount -gt 0) {
                $lines += ('   files hit    : NONE - every one of the ' + $A.FileCount + ' files is complete')
            }
        }
        if ($A.Geometry -and $A.Geometry.Ok) {
            foreach ($gl in $A.Geometry.Lines) { $lines += ('   ' + $gl) }
        } elseif ($R.Status -like 'ERRORS*' -or $R.Status -like 'FAILED*' -or $R.Status -like 'SUSPECT*') {
            # a missing map must always say WHY - silence reads as staleness
            $why = 'fewer than 3 mappable bad sectors'
            if ($A.IsAudio) { $why = 'audio disc - no data structure to map' }
            elseif ($A.Partial) { $why = 'dump incomplete; the map would be a half-truth' }
            $lines += ('   location   : not mappable - ' + $why)
        }
        $lines += ''
    }
    if ((-not $A -or -not $A.Ok) -and ($R.Status -like 'ERRORS*' -or $R.Status -like 'FAILED*')) {
        $lines += ' WHAT THIS DISC IS'
        $lines += '   analysis     : unavailable for this dump'
        $lines += '   location   : not mappable - analysis unavailable'
        $lines += ''
    }
    if ($R.Scsi -and $R.Scsi.Total -gt 0) {
        $lines += (' SCSI ERRORS   : {0} during reads - {1} disc-surface (MEDIUM), {2} drive-side (HARDWARE), {3} other' -f `
                   $R.Scsi.Total, $R.Scsi.Medium, $R.Scsi.Hardware, $R.Scsi.Other)
        if ($R.Scsi.Hardware -gt $R.Scsi.Medium) {
            $lines += '   Mostly drive-side: the DRIVE misbehaved (USB link or power), the disc'
            $lines += '   may be fine where those happened. Fix the connection before blaming the disc.'
        }
        $lines += ''
    }
    # Proof sections only a real rip can produce: when this rewrite did not
    # produce a fresh version, CARRY the previous report's forward verbatim.
    if ($R.Carry -and $R.Carry.Count -gt 0) {
        foreach ($key in @('MOUNTABLE COPY', 'ARCHIVE CHECK', 'READ-BACK', 'SCSI ERRORS')) {
            $fresh = $false
            switch ($key) {
                'MOUNTABLE COPY' { $fresh = ($R.Iso -and $R.Iso.Made) }
                'ARCHIVE CHECK'  { $fresh = ($R.Hashes -and $R.Hashes.Checked -gt 0) }
                'READ-BACK'      { $fresh = ($R.ReadBack -and $R.ReadBack.Ran) }
                'SCSI ERRORS'    { $fresh = ($R.Scsi -and $R.Scsi.Total -gt 0) }
            }
            if (-not $fresh -and $R.Carry.ContainsKey($key)) {
                $lines += $R.Carry[$key]
                $lines += '   [carried forward from the original rip - evidence is never erased]'
                $lines += ''
            }
        }
    }
    if ($R.Iso -and $R.Iso.Made) {
        $lines += ' MOUNTABLE COPY'
        $lines += ('   ' + (Split-Path $R.Iso.Path -Leaf))
        $lines += '   Double-click that .iso in Explorer to mount it as a drive letter.'
        $lines += ''
    }
    if ($R.Hashes -and $R.Hashes.Checked -gt 0) {
        if ($R.Hashes.Verified) {
            $lines += (' ARCHIVE CHECK : all ' + $R.Hashes.Checked + ' files match their recorded hashes')
        } else {
            $lines += ' ARCHIVE CHECK : FAILED'
            foreach ($b in $R.Hashes.Bad) { $lines += ('   ' + $b) }
        }
    }
    if ($R.ReadBack -and $R.ReadBack.Ran) {
        $rb = $R.ReadBack
        if ($rb.Verified) {
            $lines += (' READ-BACK     : VERIFIED - a second independent read of the disc agreed')
            $lines += ('                 on all ' + $rb.Compared + ' sectors, including which ' + $rb.BothUnread)
            $lines += ('                 are unreadable. Nothing here rests on one lucky read.')
        } else {
            $lines += ' READ-BACK     : DIFFERENCES FOUND'
            $lines += ('                 identical ' + $rb.Identical + ' of ' + $rb.Compared)
            if ($rb.OnlyNew -gt 0)  { $lines += ('                 ' + $rb.OnlyNew + ' sectors the second read got and this archive lacks') }
            if ($rb.OnlyOld -gt 0)  { $lines += ('                 ' + $rb.OnlyOld + ' sectors this archive has and the second read missed') }
            if ($rb.RealDiff -gt 0) { $lines += ('                 ' + $rb.RealDiff + ' sectors returned DIFFERENT real data - investigate') }
        }
    }
    if (($R.Hashes -and $R.Hashes.Checked -gt 0) -or $R.ReadBack) { $lines += '' }
    if ($R.Roms -and $R.Roms.Count -gt 0) {
        $lines += ' FILES / HASHES'
        foreach ($x in $R.Roms) {
            $lines += ('   ' + $x.Name)
            $lines += ('      size ' + $x.Size + '  crc32 ' + $x.CRC + '  md5 ' + $x.MD5)
            $lines += ('      sha1 ' + $x.SHA1)
        }
        $lines += ''
    }
    if ($R.ErrorLines -and $R.ErrorLines.Count -gt 0) {
        $lines += ' NOTABLE LINES FROM THE REDUMPER LOG'
        foreach ($e in ($R.ErrorLines | Select-Object -First 60)) {
            $t = $e
            if ($t.Length -gt 220) { $t = $t.Substring(0, 217) + '...' }
            $lines += ('   ' + $t)
        }
        $lines += ''
    }
    $lines += ' KEEP EVERY FILE IN THIS FOLDER.'
    $lines += ' The .log and .state files are how future-you knows which sectors'
    $lines += ' are real data and which are filler. They are tiny. Never delete them.'
    $lines += '================================================================'
    $p = Join-Path $R.Out '_REPORT.txt'
    Write-Utf8 -Path $p -Text (($lines -join "`r`n") + "`r`n")
    return $p
}

# The schema for the per-disc CSV append. The full rebuild (Invoke-IndexMode)
# emits the same eleven columns from report parsing - keep the two in step.
function New-IndexRow {
    param($R)
    $SizeGB = 0
    try {
        $sum = (Get-ChildItem -LiteralPath $R.Out -File -Recurse -ErrorAction SilentlyContinue |
                Measure-Object Length -Sum).Sum
        if ($sum) { $SizeGB = [math]::Round($sum / 1GB, 2) }
    } catch { }
    $prot = ''; $hyb = ''
    if ($R.Analysis -and $R.Analysis.Ok) {
        if ($R.Analysis.Protection.Count -gt 0) { $prot = ($R.Analysis.Protection -join ', ') }
        if ($R.Analysis.Hybrid) { $hyb = 'Mac+PC' }
    }
    return [pscustomobject]@{
        Date       = $R.Finished
        Name       = $R.Name
        Status     = $R.Status
        Media      = $R.Media
        Protection = $prot
        Hybrid     = $hyb
        BadSectors = $R.BadEnd
        SizeGB     = $SizeGB
        Split      = $R.Split
        Duration   = $R.Duration
        Folder     = $R.Out
    }
}

function Update-Index {
    param($R, [string]$Root)
    $csv = Join-Path $Root '_ARCHIVE-INDEX.csv'
    $row = New-IndexRow -R $R
    try {
        $expected = '"Date","Name","Status","Media","Protection","Hybrid","BadSectors","SizeGB","Split","Duration","Folder"'
        if (Test-Path -LiteralPath $csv) {
            $header = ''
            $headerReadOk = $false
            try {
                # writer-tolerant sharing: another RIP window may be mid-append
                $hfs = [System.IO.File]::Open($csv, 'Open', 'Read', 'ReadWrite')
                try {
                    $hsr = New-Object System.IO.StreamReader($hfs)
                    $header = $hsr.ReadLine()
                } finally { $hfs.Dispose() }
                $headerReadOk = $true
            } catch { }
            # A transient lock must trigger the cheap append, never the full
            # rewrite that could drop a concurrent window's freshly added row.
            if (-not $headerReadOk) { $header = $expected }
            if ($header -eq $expected) {
                # Same schema: append one row without touching the rest of the
                # file - no full rewrite, and no window where a crash could
                # leave the index half-written.
                $row | Export-Csv -LiteralPath $csv -Append -NoTypeInformation -Encoding UTF8
                return
            }
            # Older schema: re-emit everything through the current one, into a
            # temp file first so the real index is never in a torn state.
            $rows = @()
            foreach ($old in @(Import-Csv -LiteralPath $csv -Encoding UTF8 -ErrorAction SilentlyContinue)) {
                $rows += [pscustomobject]@{
                    Date       = $old.Date
                    Name       = $old.Name
                    Status     = $old.Status
                    Media      = $old.Media
                    Protection = $old.Protection
                    Hybrid     = $old.Hybrid
                    BadSectors = $old.BadSectors
                    SizeGB     = $old.SizeGB
                    Split      = $old.Split
                    Duration   = $old.Duration
                    Folder     = $old.Folder
                }
            }
            $rows += $row
            # PID in the temp name so two RIP windows finishing at the same
            # moment cannot fight over one temp file.
            $tmp = $csv + ".$PID.tmp"
            $rows | Export-Csv -LiteralPath $tmp -NoTypeInformation -Encoding UTF8
            Move-Item -LiteralPath $tmp -Destination $csv -Force
            return
        }
        $row | Export-Csv -LiteralPath $csv -NoTypeInformation -Encoding UTF8
    } catch { Write-Warn2 ('could not update index: ' + $_.Exception.Message) }
}

# Dump, but watch the error rate as it goes. If a disc turns out to be reading
# badly at this speed, kill the attempt and start again slower. Deliberately hard
# to trigger: it needs a HIGH error rate that is ALSO spread across the disc.
# A copy-protection ring or a single scuff is concentrated, and must not trigger
# a pointless slow re-read - for reference, a normal disc measured 0.003%.
function Invoke-AdaptiveDump {
    param(
        [string]$DriveLetter, [string]$Out, [string]$Name, [string]$Log,
        [int]$Speed, [int]$Retries, [bool]$Overwrite, [string[]]$Extra = @(),
        [int[]]$DropSpeeds = @(8, 4)
    )
    $scram = Join-Path $Out ($Name + '.scram')
    $state = Join-Path $Out ($Name + '.state')
    $logAll = ''
    $cur = $Speed
    $ovr = $Overwrite
    $downs = 0
    $code = -1

    while ($true) {
        $off = 0
        if ($Log -and (Test-Path -LiteralPath $Log)) {
            try { $off = (Get-Item -LiteralPath $Log).Length } catch { $off = 0 }
        }
        $a = @('dump', '--verbose', "--drive=$DriveLetter", "--retries=$Retries",
               "--image-path=$Out", "--image-name=$Name")
        if ($cur -gt 0) { $a += "--speed=$cur" }
        if ($ovr)       { $a += '--overwrite' }
        foreach ($e in $Extra) { $a += $e }
        $a += $script:DriveArgs

        if ($Tune.ConsoleQuiet) {
            $spdEcho = ''
            if ($cur -gt 0) { $spdEcho = "  --speed=$cur" }
            Write-Host ('     $ redumper dump' + $spdEcho) -ForegroundColor DarkGray
        } else {
            Write-Host ('     $ redumper ' + ($a -join ' ')) -ForegroundColor DarkGray
        }
        $quoted = @()
        foreach ($x in $a) { if ($x -match '\s') { $quoted += ('"' + $x + '"') } else { $quoted += $x } }

        # The error-rate watch: a check every 5 s of the .state written so far.
        # A copy-protection ring or one scuff is concentrated and never trips
        # it; only a HIGH error rate SPREAD across the disc does. The "has the
        # drive started returning noise" check deliberately does NOT live here:
        # the .scram is the scrambled stream shifted by the write offset, so
        # sync patterns are not at fixed boundaries - that check runs after the
        # split, on the descrambled .bin (the NoSync figure in Get-DiscAnalysis).
        $tooSlow = $false
        # A RESUMED dump's .scram/.state carry the previous session's damage in
        # full - judging them would condemn this session's read instantly and
        # then destroy the resume with an --overwrite restart. Never watch a
        # resume. (The watch is also CD-only: it measures the .scram.)
        $resuming = (-not $ovr) -and (Test-Path -LiteralPath $state)
        $canDrop = ($Tune.AutoSlowOnErrors -and $downs -lt $Tune.SpeedMaxDownshifts -and
                    (-not $resuming) -and
                    ($cur -eq 0 -or $cur -gt $Tune.SpeedFloor) -and (Initialize-StateScanner))

        if (Initialize-RdRunner) {
            try {
                $disp = Invoke-RdDisplay -ArgLine ($quoted -join ' ') `
                                         -LifeFiles @($scram, (Join-Path $Out ($Name + '.iso'))) `
                                         -WatchScram $scram -WatchState $state `
                                         -WatchSpeed $cur -CanDrop $canDrop
                $code = $disp.Code
                $tooSlow = [bool]$disp.Killed
            } catch {
                Write-Err2 ('could not run redumper: ' + $_.Exception.Message)
                return [pscustomobject]@{ Code = -1; Log = ''; FinalSpeed = $cur; Downshifts = $downs }
            }
            if ($Log) { $logAll += (Get-LogSince -Path $Log -Offset $off) }
        } else {
            # Fallback when the runner cannot compile: redumper owns the
            # console and the watch polls it from outside.
            $proc = $null
            try {
                $proc = Start-Process -FilePath $script:Rd -ArgumentList $quoted `
                                      -NoNewWindow -PassThru -ErrorAction Stop
            } catch {
                Write-Err2 ('could not run redumper: ' + $_.Exception.Message)
                return [pscustomobject]@{ Code = -1; Log = ''; FinalSpeed = $cur; Downshifts = $downs }
            }
            while (-not $proc.HasExited) {
                Start-Sleep -Seconds 5
                if (-not $canDrop) { continue }
                if (-not (Test-Path -LiteralPath $scram) -or -not (Test-Path -LiteralPath $state)) { continue }
                try {
                    $read = [long]((Get-Item -LiteralPath $scram).Length / 2352)
                    if ($read -lt $Tune.SpeedWatchMinSec) { continue }
                    $r = [RdState]::ScanRange($state, 588, ($read * 588))
                    $badSec = $r[0]
                    if ($badSec -lt 1) { continue }
                    $density = 100.0 * $badSec / [double]$read
                    $spread  = 0.0
                    if ($r[2] -gt $r[1]) { $spread = 100.0 * ($r[2] - $r[1]) / [double]$read }
                    if ($density -ge $Tune.SpeedWatchDensity -and $spread -ge $Tune.SpeedWatchSpread) {
                        Write-Host ''
                        $spdTxt = "speed $cur"
                        if ($cur -le 0 -or $cur -ge 16) { $spdTxt = "the drive's maximum speed" }
                        Write-Warn2 ('This disc is reading badly at {0}: {1:N2}% of sectors have errors,' -f $spdTxt, $density)
                        Write-Warn2 ('spread over {0:N0}% of the disc. That is the pattern of a struggling read,' -f $spread)
                        Write-Warn2 ('not damage in one spot. Starting again at a lower speed.')
                        $tooSlow = $true
                        try { $proc.Kill() } catch { }
                        break
                    }
                } catch { }
            }
            try { $proc.WaitForExit() } catch { }
            try { $code = $proc.ExitCode } catch { $code = -1 }
            if ($Log) { $logAll += (Get-LogSince -Path $Log -Offset $off) }
            # If redumper finished on its own in the instant before the kill
            # landed, exit code 0 proves the dump completed - keep it.
            if ($tooSlow -and $code -eq 0) { $tooSlow = $false }
        }

        if (-not $tooSlow) { break }
        $downs++
        if ($cur -eq 0 -or $cur -gt $DropSpeeds[0]) {
            # falling out of full speed - jump straight onto the ladder rather
            # than halving a maximum-speed request one step at a time
            $idx = [Math]::Min($downs - 1, $DropSpeeds.Count - 1)
            $cur = $DropSpeeds[$idx]
        } else {
            $cur = [int][math]::Floor($cur / 2)
        }
        if ($cur -lt $Tune.SpeedFloor) { $cur = $Tune.SpeedFloor }
        $ovr = $true
        Write-Info ("Retrying the whole disc at speed $cur.")
    }

    return [pscustomobject]@{ Code = $code; Log = $logAll; FinalSpeed = $cur; Downshifts = $downs }
}

# ========================================================== pipeline stages ==
# Each of these is a self-contained step used both by the automatic run and by
# the individual buttons, so the two can never behave differently.

# Windows mounts .iso by double-clicking; it cannot mount .bin/.cue. A Mode 1
# sector is 16 bytes header + 2048 of data + 288 of error correction, so this is
# a lossless mechanical extraction. The .bin is never touched.
function New-IsoFromBin {
    param([string]$Out, [string]$Name)
    $res = [pscustomobject]@{ Made = $false; Path = ''; Reason = ''; Sectors = 0; Filler = 0 }
    $bin = Join-Path $Out ($Name + '.bin')
    if (-not (Test-Path -LiteralPath $bin)) { $res.Reason = 'no single-track .bin (multi-track disc, or not a CD dump)'; return $res }

    $cue = Join-Path $Out ($Name + '.cue')
    if (-not (Test-Path -LiteralPath $cue)) {
        # Without the cue the track layout is unknown - converting blind can
        # produce a confident-looking .iso full of nothing.
        $res.Reason = 'no .cue - cannot verify the track layout'
        return $res
    }
    $tracks = 0; $modes = @()
    foreach ($ln in (Get-Content -LiteralPath $cue -Encoding UTF8 -ErrorAction SilentlyContinue)) {
        if ($ln -match '^\s*TRACK\s+(\d+)\s+(\S+)') { $tracks++; $modes += $Matches[2].ToUpper() }
    }
    if ($tracks -eq 0) {
        # an unreadable or empty cue must not bypass the layout checks
        $res.Reason = 'the .cue lists no tracks - cannot verify the layout'
        return $res
    }
    if ($tracks -gt 1) {
        $res.Reason = "$tracks tracks (" + ($modes -join ', ') + ') - an ISO would drop the audio'
        return $res
    }
    if ($tracks -eq 1 -and $modes[0] -notlike 'MODE1*') {
        $res.Reason = 'track is ' + $modes[0] + ', not MODE1'
        return $res
    }
    if (-not (Initialize-Analyzer)) { $res.Reason = 'converter unavailable'; return $res }

    # NOT "<name>.iso": redumper reads that as a DVD dump and its split/refine
    # then quietly do nothing on this CD. The suffix keeps them out of each other's way.
    $iso = Join-Path $Out ($Name + ' (mountable).iso')
    try {
        $r = [CdCheck]::BinToIso($bin, $iso)
        if ($r[0] -le 0) {
            try { Remove-Item -LiteralPath $iso -Force -ErrorAction Stop } catch { }
            $res.Reason = 'conversion produced no sectors'
            return $res
        }
        $res.Made = $true; $res.Path = $iso; $res.Sectors = $r[0]; $res.Filler = $r[2]
    } catch { $res.Reason = $_.Exception.Message }
    return $res
}

# Re-read what we just wrote and compare with the hashes redumper reported.
# Catches a bad write to the archive drive, which nothing else would notice.
function Test-DumpHashes {
    param([string]$Out, [string]$Name)
    $res = [pscustomobject]@{ Checked = 0; Ok = 0; Bad = @(); Verified = $false }
    $dat = Join-Path $Out ($Name + '.dat')
    if (-not (Test-Path -LiteralPath $dat)) { return $res }
    $bad = @()
    foreach ($r in @(Get-DatRoms $dat)) {
        $f = Join-Path $Out $r.Name
        $res.Checked++
        if (-not (Test-Path -LiteralPath $f)) {
            # An encoding hiccup in tool output must never fail a file that is
            # actually there - fall back to matching by extension + exact size.
            $alt = $null
            if ($r.Size) {
                $ext2 = [System.IO.Path]::GetExtension($r.Name)
                $alt = Get-ChildItem -LiteralPath $Out -File -ErrorAction SilentlyContinue |
                       Where-Object { $_.Extension -eq $ext2 -and ('' + $_.Length) -eq $r.Size } |
                       Select-Object -First 1
            }
            if ($alt) { $f = $alt.FullName }
            else { $bad += ($r.Name + '  MISSING'); continue }
        }
        if ($r.Size) {
            $sz = (Get-Item -LiteralPath $f).Length
            if ("$sz" -ne $r.Size) { $bad += ($r.Name + '  WRONG SIZE'); continue }
        }
        if ($r.SHA1) {
            $h = Get-FileHashEta -Path $f -Algorithm SHA1 -Label ('checking ' + $r.Name)
            if (-not $h) { $bad += ($r.Name + '  UNREADABLE (locked by another program?)'); continue }
            if ($h -ne $r.SHA1.ToUpper()) { $bad += ($r.Name + '  SHA1 MISMATCH'); continue }
        }
        $res.Ok++
    }
    $res.Bad = $bad
    $res.Verified = ($res.Checked -gt 0 -and $bad.Count -eq 0)
    return $res
}

# Read the physical disc a second time and compare sector by sector. The disc
# must already be in the drive.
function Invoke-ReadBackCheck {
    param([string]$Out, [string]$Name, [string]$Family, [string]$DriveLetter,
          [string[]]$DumpExtra = @())
    $res = [pscustomobject]@{
        Ran = $false; Reason = ''; Compared = 0; Identical = 0; BothUnread = 0
        OnlyNew = 0; OnlyOld = 0; RealDiff = 0; SecA = 0; SecB = 0
        TempPath = ''; Verified = $false
    }
    $ext = '.bin'; $secSize = 2352; $dataOff = 16; $dataLen = 2048
    if ($Family -eq 'ISO') { $ext = '.iso'; $secSize = 2048; $dataOff = 0; $dataLen = 2048 }
    $orig = Join-Path $Out ($Name + $ext)
    $useScram = $false
    if ($Family -eq 'CD' -and -not (Test-Path -LiteralPath $orig)) {
        # Multi-track dump: there is no single Name.bin to compare. The raw
        # .scram streams cover the whole disc for both reads - compare those.
        $scramPath = Join-Path $Out ($Name + '.scram')
        if (Test-Path -LiteralPath $scramPath) {
            $orig = $scramPath; $ext = '.scram'; $secSize = 2352; $dataOff = 0; $dataLen = 2352
            $useScram = $true
        }
    }
    if (-not (Test-Path -LiteralPath $orig)) { $res.Reason = "no $ext to compare against"; return $res }
    if (-not (Initialize-Analyzer)) { $res.Reason = 'comparator unavailable'; return $res }

    # The second read writes a complete extra copy of everything redumper
    # produces - size the space requirement from the image actually on disk
    # instead of a token 3 GB (a BD read-back can need 50 GB).
    $factor = 1.15
    if ($Family -eq 'CD') { $factor = 2.6; if ($useScram) { $factor = 1.5 } }
    $origGB = 0.0
    try { $origGB = (Get-Item -LiteralPath $orig).Length / 1GB } catch { }
    $needGB = [math]::Max(1.0, [math]::Round($origGB * $factor, 1))
    $free = Get-FreeGB $Out
    if ($free -ge 0 -and $free -lt $needGB) {
        $res.Reason = "only $free GB free - the second read needs about $needGB GB"
        return $res
    }

    $tmp = Join-Path $Out '_readback'
    if (Test-Path -LiteralPath $tmp) {
        try { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction Stop } catch { }
    }
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    $tmpLog = Join-Path $tmp ($Name + '.log')

    Write-Info 'Reading the disc a second time, independently, to compare.'
    $a = @('dump', '--verbose', "--drive=$DriveLetter", '--retries=4',
           "--image-path=$tmp", "--image-name=$Name", '--overwrite') + $DumpExtra
    [void](Invoke-Rd -RdArgs $a -LogPath $tmpLog)
    if (-not (Test-Path -LiteralPath (Join-Path $tmp ($Name + '.state')))) {
        $res.Reason = 'the second read produced nothing'
        try { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction Stop } catch { }
        return $res
    }
    if ($Family -eq 'CD' -and -not $useScram) {
        # If the archived image needed the offset-shift correction, the second
        # split needs it too - otherwise the comparison reports thousands of
        # "different real data" sectors on a perfectly consistent disc.
        $sx = @()
        try {
            $ol = Get-Content -LiteralPath (Join-Path $Out ($Name + '.log')) -Raw -Encoding UTF8 -ErrorAction Stop
            if ($ol -match '(?i)offset shift detected') { $sx += '--correct-offset-shift' }
        } catch { }
        [void](Invoke-Rd -RdArgs (@('split', '--verbose', '--force-split', '--overwrite') + $sx +
                                   @("--image-path=$tmp", "--image-name=$Name")) -LogPath $tmpLog)
    }
    $copy = Join-Path $tmp ($Name + $ext)
    if (-not (Test-Path -LiteralPath $copy)) {
        $res.Reason = 'the second read produced no comparable image'
        try { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction Stop } catch { }
        return $res
    }

    $c = [CdCheck]::CompareImages($orig, $copy, $secSize, $dataOff, $dataLen)
    $res.Ran = $true
    $res.Compared = $c[0]; $res.Identical = $c[1]; $res.BothUnread = $c[2]
    $res.OnlyNew = $c[3]; $res.OnlyOld = $c[4]; $res.RealDiff = $c[5]
    $res.SecA = $c[6]; $res.SecB = $c[7]
    $res.Verified = ($c[3] -eq 0 -and $c[4] -eq 0 -and $c[5] -eq 0)

    # Keep the second read only when it is evidence of something worth seeing.
    if ($c[5] -eq 0 -and $c[3] -eq 0) {
        try { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction Stop } catch { $res.TempPath = $tmp }
    } else { $res.TempPath = $tmp }
    return $res
}

function Show-ReadBack {
    param($R)
    if (-not $R.Ran) { Write-Warn2 ('read-back skipped: ' + $R.Reason); return }
    Write-Host ('   sectors compared       : ' + $R.Compared) -ForegroundColor Gray
    Write-Host ('   byte-for-byte identical: ' + $R.Identical) -ForegroundColor Gray
    Write-Host ('   unreadable in both     : ' + $R.BothUnread + '  (consistent)') -ForegroundColor Gray
    if ($R.SecA -ne $R.SecB) {
        Write-Warn2 ('image lengths differ: archive ' + $R.SecA + ', second read ' + $R.SecB)
    }
    if ($R.Verified) {
        Write-Host '   VERIFIED - two independent reads agree exactly.' -ForegroundColor Green
    }
    if ($R.OnlyNew -gt 0) {
        Write-Host ('   ' + $R.OnlyNew + ' sectors the second read got that the archive lacks.') -ForegroundColor Yellow
        Write-Host '   Run RESCUE.bat to merge them in properly.' -ForegroundColor Yellow
    }
    if ($R.OnlyOld -gt 0) {
        Write-Host ('   ' + $R.OnlyOld + ' sectors the archive has that the second read missed.') -ForegroundColor Gray
        Write-Host '   Normal on a marginal disc - the archive is the better copy.' -ForegroundColor Gray
    }
    if ($R.RealDiff -gt 0) {
        Write-Host ('   ' + $R.RealDiff + ' sectors returned DIFFERENT real data on the two reads.') -ForegroundColor Red
        Write-Host '   Suspect the drive, the USB link, or a disc degrading as you read.' -ForegroundColor Red
    }
    if ($R.TempPath) { Write-Info ('second read kept at: ' + $R.TempPath) }
}

# ================================================= the actual dumping logic ==
# Retries cost time roughly linearly in (damaged sectors x retries). A fixed ladder
# like 20/100/400 is fine on a disc with 5 bad sectors and ruinous on one with 581 -
# the same ladder would run for over a day. So: make the first pass a cheap
# calibration pass, measure what a single re-read attempt actually costs on THIS
# disc in THIS drive, then size every later pass to the time budget that is left.
function Invoke-RefineLoop {
    param(
        [string]$DriveLetter, [string]$Out, [string]$Name, [string]$Log,
        [int]$BadSectors, [int[]]$SpeedList, [int]$BudgetMin,
        [int]$MaxPasses = 3, [int]$FirstRetries = 2, [int]$MaxRetries = 1000,
        [switch]$Subchannel, [switch]$Force, [string[]]$Extra = @()
    )
    $state = Join-Path $Out ($Name + '.state')
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $budgetSec = $BudgetMin * 60.0
    $bad = [math]::Max(1, $BadSectors)
    $noGain = 0
    $done = 0
    $logAll = ''
    $costPerAttempt = 0.0
    $retries = $FirstRetries
    $changed = $false
    # Baseline for gain detection - one .state read per pass from here on.
    $badUnitsBefore = Get-StateBadUnits $state
    $fpBefore = ''
    if ($badUnitsBefore -lt 0) { $fpBefore = Get-StateFingerprint $state }

    for ($i = 0; $i -lt $MaxPasses; $i++) {
        $remaining = $budgetSec - $sw.Elapsed.TotalSeconds
        if ($remaining -lt 30) {
            Write-Warn2 ("refine budget ({0} min) is used up - stopping here." -f $BudgetMin)
            Write-Info  'RESCUE.bat picks up exactly where this left off.'
            break
        }

        if ($i -gt 0) {
            if ($costPerAttempt -le 0) { break }
            # last pass gets everything left; earlier passes get a slice
            $share = $remaining
            if ($i -lt ($MaxPasses - 1)) { $share = $remaining * 0.35 }
            $retries = [int][math]::Floor($share / ($bad * $costPerAttempt))
            if ($retries -le $FirstRetries) {
                Write-Warn2 ("no room for a deeper pass - {0} damaged sectors is a lot of re-reading." -f $bad)
                Write-Info  'A different drive is worth far more than more retries here. See RESCUE.bat.'
                break
            }
            if ($retries -gt $MaxRetries) { $retries = $MaxRetries }
        }

        $spd = 0
        if ($SpeedList.Count -gt 0) {
            $idx = [Math]::Min($i, $SpeedList.Count - 1)
            $spd = $SpeedList[$idx]
        }
        $etaTxt = ''
        if ($costPerAttempt -gt 0) {
            $etaTxt = ('  ~{0:N0} min' -f (($bad * $retries * $costPerAttempt) / 60.0))
        }
        Write-Step ("Refine pass {0} of {1}  (retries {2}{3}){4}" -f ($i + 1), $MaxPasses, $retries,
                    $(if ($spd -gt 0) { ", speed $spd" } else { '' }), $etaTxt)
        if ($i -eq 0) { Write-Info 'First pass is deliberately shallow - it measures how slow this disc is.' }
        Write-Info ("Re-reading {0} damaged sectors. Good reads get merged in." -f $bad)

        $a = @('refine', '--verbose', "--drive=$DriveLetter", "--retries=$retries",
               "--image-path=$Out", "--image-name=$Name")
        if ($spd -gt 0)  { $a += "--speed=$spd" }
        if ($Subchannel) { $a += '--refine-subchannel' }
        if ($Force)      { $a += '--force-refine' }
        foreach ($e in $Extra) { $a += $e }

        $passSw = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-Rd -RdArgs $a -LogPath $Log
        $passSw.Stop()
        $logAll += $r.Log
        $done = $i + 1
        $costPerAttempt = $passSw.Elapsed.TotalSeconds / [double]($bad * [math]::Max(1, $retries))

        if ($r.Code -ne 0) {
            if ($r.Log -match '(?i)toc') {
                Write-Warn2 'redumper refused: the disc TOC does not match this dump.'
                Write-Info  'That means a DIFFERENT disc is in the drive, or the drive reports the TOC differently.'
                Write-Info  'If you are certain it is the same disc, re-run with -ForceRefine.'
                break
            }
            Write-Warn2 "pass $done returned an error - normal on a rotting disc, carrying on."
        }

        # If this pass was dominated by DRIVE-side failures (resets, USB
        # brownouts) rather than disc read errors, more passes cannot help -
        # they would grind the budget away against a hardware problem.
        $prof = Get-ScsiErrorProfile $r.Log
        if ($prof.Total -ge 50 -and $prof.Hardware -ge [int]($prof.Total * 0.8)) {
            Write-Warn2 ("pass {0}: {1} of {2} errors were the DRIVE misbehaving (resets), not the disc." -f $done, $prof.Hardware, $prof.Total)
            Write-Warn2 'Fix the drive side first (rear USB port, no hub, short cable), then run'
            Write-Warn2 'RESCUE.bat - continuing to hammer the disc now cannot help. Stopping.'
            break
        }

        # "Gain" means the number of still-bad units went DOWN. This reads the
        # .state once per pass instead of MD5-hashing all of it twice, and a
        # 0 (SCSI error) flipping to 1 (C2 error) no longer counts as progress
        # and earns the loop a useless extra pass.
        $gained = $false
        if ($badUnitsBefore -ge 0) {
            $badUnitsAfter = Get-StateBadUnits $state
            $gained = ($badUnitsAfter -ge 0 -and $badUnitsAfter -lt $badUnitsBefore)
            if ($badUnitsAfter -ge 0) { $badUnitsBefore = $badUnitsAfter }
        } else {
            $fpAfter = Get-StateFingerprint $state
            $gained = -not ($fpBefore -and $fpAfter -and $fpBefore -eq $fpAfter)
            $fpBefore = $fpAfter
        }
        if (-not $gained) {
            $noGain++
            Write-Warn2 ("pass {0} recovered nothing ({1} in a row, took {2:N0} min)." -f $done, $noGain, $passSw.Elapsed.TotalMinutes)
            if ($noGain -ge $Tune.NoGainPassesStop) {
                Write-Info 'This drive has given all it can. A different drive is the next real lever.'
                break
            }
        }
        else {
            $changed = $true
            $noGain = 0
            Write-Ok ("pass {0} recovered new sectors (took {1:N0} min)." -f $done, $passSw.Elapsed.TotalMinutes)
        }
    }
    $sw.Stop()
    return [pscustomobject]@{ Passes = $done; Log = $logAll; Minutes = [math]::Round($sw.Elapsed.TotalMinutes, 1)
                              Changed = $changed }
}

function Complete-Dump {
    param([string]$Out, [string]$Name, [string]$Log, [string]$Family, [string]$PreSplit = '',
          [string[]]$SplitExtra = @())
    $res = [pscustomobject]@{ Split = 'n/a'; Log = ''; Roms = @(); Clean = $true }

    if ($Family -eq 'CD') {
        Write-Step 'Scanning for copy protection (SafeDisc / SecuROM / LibCrypt ...)'
        $r = Invoke-Rd -RdArgs @('protection', '--verbose', "--image-path=$Out", "--image-name=$Name") -LogPath $Log
        $res.Log += $r.Log
        if ($r.Code -ne 0) { Write-Warn2 'protection scan reported an issue (not fatal).' }

        if ($PreSplit -eq 'clean') {
            # The clean-split probe already wrote the BIN/CUE. No point doing it twice.
            Write-Ok 'Tracks were already split cleanly - not redoing it.'
            $res.Split = 'clean'
        }
        elseif ($PreSplit -eq 'forced') {
            Write-Ok 'Image was already built during analysis - not splitting twice.'
            $res.Split = 'forced (errors remain)'
            $res.Clean = $false
        }
        else {
            Write-Step 'Splitting into BIN/CUE tracks'
            $sa = @('split', '--verbose', '--overwrite') + $SplitExtra +
                  @("--image-path=$Out", "--image-name=$Name")
            $r = Invoke-Rd -RdArgs $sa -LogPath $Log
            $res.Log += $r.Log
            if ($r.Code -eq 0) {
                $res.Split = 'clean'
                Write-Ok 'Clean split - every sector in every track was read successfully.'
            }
            else {
                Write-Warn2 'Clean split refused: some sectors are still unrecoverable.'
                Write-Info  'Forcing the split so you still get a usable, playable image.'
                $sa2 = @('split', '--verbose', '--force-split', '--overwrite') + $SplitExtra +
                       @("--image-path=$Out", "--image-name=$Name")
                $r = Invoke-Rd -RdArgs $sa2 -LogPath $Log
                $res.Log += $r.Log
                if ($r.Code -eq 0) { $res.Split = 'forced (errors remain)' }
                else { $res.Split = 'FAILED' }
                $res.Clean = $false
            }
        }
    }

    Write-Step 'Hashing'
    $r = Invoke-Rd -RdArgs @('hash', '--verbose', "--image-path=$Out", "--image-name=$Name") -LogPath $Log
    $res.Log += $r.Log
    $dat = Save-Dat -LogText $r.Log -Out $Out -Name $Name
    if ($dat) { Write-Ok ("hashes saved to " + (Split-Path $dat -Leaf)); $res.Roms = @(Get-DatRoms $dat) }

    Write-Step 'Image info'
    $r = Invoke-Rd -RdArgs @('info', '--verbose', "--image-path=$Out", "--image-name=$Name") -LogPath $Log
    $res.Log += $r.Log

    return $res
}

# ============================================================== ARCHIVE MODE ==
function Invoke-ArchiveLoop {
    param([string]$OutRoot, $DriveObj)

    $count = 0
    while ($true) {
        Write-Head 'INSERT THE NEXT DISC'
        Write-Info ("archive : " + $OutRoot)
        Write-Info ("drive   : " + $DriveObj.Letter + '  ' + $DriveObj.Caption)
        if ($count -gt 0) { Write-Info ("done this session : $count") }

        if (-not (Wait-ForDisc $DriveObj.Letter)) { break }

        $media = 'UNKNOWN'
        if ($Type -ne 'AUTO') {
            $media = $Type
        } else {
            # MediaLoaded flips before the filesystem is mounted - give it a moment.
            for ($try = 0; $try -lt 8; $try++) {
                $media = Get-MediaKind $DriveObj.Letter
                if ($media -ne 'UNKNOWN') { break }
                Start-Sleep -Milliseconds 1500
            }
        }
        $label = Get-DiscLabel $DriveObj.Letter
        # No volume at all (media UNKNOWN) means no label is ever coming -
        # do not burn another two seconds waiting for one.
        if (-not $label -and $media -ne 'UNKNOWN') { Start-Sleep -Seconds 2; $label = Get-DiscLabel $DriveObj.Letter }
        $guess = Format-LabelGuess $label

        Write-Host ''
        if ($media -eq 'UNKNOWN') {
            Write-Warn2 'Could not identify the media type - redumper will work it out on its own.'
        } else {
            Write-Ok ("Media detected: $media")
        }
        if ($label) { Write-Info ("Disc label: $label") }
        else { Write-Info 'No readable volume label (audio CD, or the filesystem is damaged).' }

        # ---- name ----
        $discName = ''
        if ($Name) { $discName = New-SafeName $Name; $script:Name = '' }
        while (-not $discName) {
            Write-Host ''
            if ($guess) {
                Write-Host "  Disc name [" -NoNewline -ForegroundColor White
                Write-Host $guess -NoNewline -ForegroundColor Cyan
                Write-Host "] : " -NoNewline -ForegroundColor White
            } else {
                Write-Host '  Disc name (blank = quit) : ' -NoNewline -ForegroundColor White
            }
            $typed = Read-Host
            if (-not $typed) {
                if ($guess) { $discName = $guess } else { return $count }
            } else {
                if ($typed.Trim().ToUpper() -eq 'Q') { return $count }
                $discName = New-SafeName $typed
            }
        }
        Write-Info ("Using name: $discName")

        $out = (Join-Path $OutRoot $discName).TrimEnd('\')
        $log = Join-Path $out ($discName + '.log')
        $state = Join-Path $out ($discName + '.state')

        $fromScratch = $false
        $refineOnly = $false
        if ((Test-Path -LiteralPath $state) -and $Overwrite) {
            Write-Warn2 'An existing dump is being redumped from scratch (-Overwrite).'
            $fromScratch = $true
        }
        elseif (Test-Path -LiteralPath $state) {
            if (Test-DumpActive $out) {
                Write-Err2 'A dump with that name is being written RIGHT NOW (another window?).'
                Write-Info  'Two rips must never share one folder - give this disc its own name.'
                continue
            }
            # Does the inserted disc even LOOK like the disc this dump came
            # from? Same-name-different-disc is how an archive eats itself:
            # Continue would be refused by redumper's TOC check, but Overwrite
            # would silently destroy the OTHER disc's dump.
            $oldLabel = ''
            try {
                $cf = Join-Path $out '_CONTENTS.txt'
                if (Test-Path -LiteralPath $cf) {
                    foreach ($l in (Get-Content -LiteralPath $cf -TotalCount 8 -Encoding UTF8)) {
                        if ($l -match '^volume\s*:\s*(.+)$') { $oldLabel = $Matches[1].Trim() }
                    }
                }
                if (-not $oldLabel) {
                    $rpX = Join-Path $out '_REPORT.txt'
                    if (Test-Path -LiteralPath $rpX) {
                        foreach ($l in (Get-Content -LiteralPath $rpX -Encoding UTF8)) {
                            if ($l -match "filesystem\s*:\s*ISO9660[^']*'([^']+)'") { $oldLabel = $Matches[1].Trim() }
                        }
                    }
                }
            } catch { }
            if ($label -and $oldLabel -and ($label.Trim().ToUpper() -ne $oldLabel.ToUpper())) {
                Write-Host ''
                Write-Warn2 'The disc in the drive does not look like the disc this dump came from:'
                Write-Host ("     disc in drive : '" + $label + "'") -ForegroundColor Yellow
                Write-Host ("     existing dump : '" + $oldLabel + "'") -ForegroundColor Yellow
                Write-Host '     [D] Different disc - give it its own name   (recommended)' -ForegroundColor Gray
                Write-Host '     [O] Overwrite anyway - DESTROYS the existing dump' -ForegroundColor Gray
                Write-Host '     [S] Skip this disc' -ForegroundColor Gray
                $c2 = Read-Choice -Prompt 'Choice [D/O/S]:' -Keys 'DOS' -Default 'D'
                if ($c2 -eq 'S') { continue }
                if ($c2 -eq 'D') {
                    Write-Info 'Good call - the name prompt comes right back up. Pick a distinct one.'
                    continue
                }
                $fromScratch = $true
            }
            else {
            Write-Host ''
            Write-Warn2 'A dump with that name already exists here.'
            Write-Host '     [C] Continue / improve it   - re-reads everything still missing  (safe)' -ForegroundColor Gray
            Write-Host '     [O] Overwrite from scratch  - throws the existing dump away' -ForegroundColor Gray
            Write-Host '     [S] Skip this disc' -ForegroundColor Gray
            $c = Read-Choice -Prompt 'Choice [C/O/S]:' -Keys 'COS' -Default 'C'
            if ($c -eq 'S') { continue }
            if ($c -eq 'O') { $fromScratch = $true } else { $refineOnly = $true }
            }

            # 'Continue' only works if the earlier dump got far enough to be refinable.
            if ($refineOnly -and (Resolve-DumpFamily -Out $out -Name $discName) -eq 'UNKNOWN') {
                Write-Warn2 'That dump never got far enough to be continued (no image file).'
                Write-Info  'Starting it over from scratch instead.'
                $refineOnly = $false
                $fromScratch = $true
            }
            if ($refineOnly -and (Resolve-DumpFamily -Out $out -Name $discName) -eq 'CD' -and
                -not (Test-Path -LiteralPath (Join-Path $out ($discName + '.toc')))) {
                Write-Warn2 'The earlier dump has no TOC, so it cannot be continued.'
                Write-Info  'Starting it over from scratch instead.'
                $refineOnly = $false
                $fromScratch = $true
            }
        }

        # ---- free space ----
        $need = $Tune.MinFreeGB[$media]
        if (-not $need) { $need = 12 }
        # The flat per-media minimum assumes ordinary sizes. When the mounted
        # volume reports how big this disc actually is, believe it instead -
        # a triple-layer UHD or BDXL disc is 66-128 GB, not the BD default.
        try {
            $ld = Get-CimInstance Win32_LogicalDisk -Filter ("DeviceID='" + $DriveObj.Letter + "'") -ErrorAction Stop
            if ($ld -and $ld.Size -gt 0) {
                $discNeed = [int][math]::Ceiling(($ld.Size / 1GB) * 1.15)
                if ($discNeed -gt $need) { $need = $discNeed }
            }
        } catch { }
        $free = Get-FreeGB $OutRoot
        if ($free -ge 0 -and $free -lt $need) {
            Write-Err2 ("Only $free GB free on " + [System.IO.Path]::GetPathRoot($OutRoot) + " - need about $need GB for a $media.")
            Pause-Here 'Free some space, then press any key.'
            continue
        }

        if (-not (Test-Path -LiteralPath $out)) { New-Item -ItemType Directory -Path $out -Force | Out-Null }
        if ($fromScratch) {
            # A from-scratch redump may be a DIFFERENT disc under the same name -
            # never leave the previous disc's manifest posing as this one's.
            $oldManifest = Join-Path $out '_CONTENTS.txt'
            if (Test-Path -LiteralPath $oldManifest) {
                Remove-Item -LiteralPath $oldManifest -Force -ErrorAction SilentlyContinue
            }
        }

        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $allLog = ''
        $script:ScsiTally = [pscustomobject]@{ Total = 0; Medium = 0; Hardware = 0; Other = 0 }
        $script:RdErrNoteShown = $false
        $script:RdNoteShown = @{}
        $script:RdSectorCount = [long]0
        $host.UI.RawUI.WindowTitle = "Archiving: $discName"
        $dl = $DriveObj.Letter
        $dr = $Tune.DumpRetries
        # These drive flags matter to every redumper read of this disc - the
        # dump, the fallback retry, the refine passes AND the read-back.
        $extra = @()
        if ($AutoDetectDrive)  { $extra += '--auto-detect' }
        if ($LbaEndBySubcode)  { $extra += '--lba-end-by-subcode' }

        # ---------------- pass 0 : map the disc ----------------
        if (-not $refineOnly) {
            $spd = $Tune.Speeds[$media].Dump
            Write-Head ("PASS 0 - initial dump : " + $discName) 'Cyan'
            Write-Info 'Low retry count on purpose: this pass MAPS the damage quickly.'
            Write-Info 'The refine passes afterwards are what actually recovers it.'
            if ($spd -eq 0 -or $spd -ge 6) { Write-Info "Requesting the drive's rated maximum read speed - CD reads back off by themselves if the disc struggles." }

            $r = Invoke-AdaptiveDump -DriveLetter $dl -Out $out -Name $discName -Log $log `
                                     -Speed $spd -Retries $dr -Overwrite $fromScratch -Extra $extra `
                                     -DropSpeeds $Tune.Speeds[$media].Drop
            $allLog += $r.Log
            if ($r.Downshifts -gt 0) {
                Write-Warn2 ("Read speed was lowered to $($r.FinalSpeed) for this disc.")
            }

            if ($r.Code -ne 0 -and -not (Test-Path -LiteralPath $state)) {
                Write-Warn2 'First attempt failed. Retrying once at the slowest speed...'
                $a2 = @('dump', '--verbose', "--drive=$dl", '--speed=1',
                        "--retries=$dr", '--overwrite',
                        "--image-path=$out", "--image-name=$discName") + $extra
                $r = Invoke-Rd -RdArgs $a2 -LogPath $log
                $allLog += $r.Log
            }

            if (-not (Test-Path -LiteralPath $state)) {
                Write-Err2 'The dump produced nothing. Nothing to refine.'
                Write-Info 'Most common causes:'
                Write-Info '  * the disc is in upside down, or the tray never closed'
                Write-Info '  * a USB optical enclosure dropping out - try a rear USB port, or USB 2.0'
                Write-Info '  * the disc is too far gone for THIS drive - try another drive'
                Write-Info ("Read the reason in: " + $log)
                Pause-Here
                continue
            }

            if ($r.Code -ne 0) {
                # A nonzero exit WITH a state file means the dump aborted partway
                # (USB dropout, hard SCSI failure). Left alone, the unread tail
                # masquerades as a catastrophically damaged disc. Resume once -
                # dump without --overwrite picks up where it stopped.
                Write-Warn2 'The dump exited abnormally partway through. Resuming it once...'
                $a3 = @('dump', '--verbose', "--drive=$dl", "--retries=$dr",
                        "--image-path=$out", "--image-name=$discName") + $extra
                $r = Invoke-Rd -RdArgs $a3 -LogPath $log
                $allLog += $r.Log
                if ($r.Code -ne 0) {
                    Write-Warn2 'The dump still did not finish cleanly. Anything left unread will'
                    Write-Warn2 'show up as damage below - re-run this disc before trusting that.'
                }
            }

            if ($r.Log -match '(?i)drive not found in the database') {
                Write-Warn2 'redumper does not have your exact drive firmware in its database.'
                Write-Info  'It fell back to a generic profile. Check the "configuration:" line in the'
                Write-Info  'log - if dumps come out wrong, re-run with -AutoDetectDrive so redumper'
                Write-Info  'probes the sector order instead of assuming it.'
            }

            if ($allLog -match '(?i)NOT SELF-CONFIGURED YET') {
                # Sense key HARDWARE ERROR / "logical unit has not self-configured
                # yet" is the DRIVE rebooting mid-read, not the disc failing.
                Write-Warn2 'The DRIVE reset itself partway through the read - that error means the'
                Write-Warn2 'drive rebooted, NOT that the disc is bad. On a USB drive this is almost'
                Write-Warn2 'always the USB link or its power: use a rear port, skip any hub, use the'
                Write-Warn2 'short cable. The refine passes re-read whatever the reset window lost -'
                Write-Warn2 'the disc underneath is often perfectly fine. If this repeats on other'
                Write-Warn2 'discs, lower the speed (-Speed 4).'
            }

        } else {
            # [C] Continue: first make sure the DUMP itself is complete. A rip
            # stopped partway (Ctrl+C, drive reset, power) leaves a truncated
            # image whose unread tail refine alone would not reliably extend -
            # dump without --overwrite resumes exactly where it stopped, and is
            # quick when there is nothing left to read.
            Write-Head ("CONTINUING - finishing the dump first : " + $discName) 'Cyan'
            Write-Info 'Resuming exactly where the previous read stopped. Already-read sectors'
            Write-Info 'are never re-read and never overwritten.'
            $spd = $Tune.Speeds[$media].Dump
            $rc = Invoke-AdaptiveDump -DriveLetter $dl -Out $out -Name $discName -Log $log `
                                      -Speed $spd -Retries $dr -Overwrite $false -Extra $extra `
                                      -DropSpeeds $Tune.Speeds[$media].Drop
            $allLog += $rc.Log
        }

        $family = Resolve-DumpFamily -Out $out -Name $discName
        $st0 = Get-StateStats -Path $state -Out $out -Name $discName

        # DVD-Video CSS keys - only possible while the disc is still in the
        # drive, so do it now even when continuing an old dump (a rip that was
        # interrupted before this step would otherwise never get its keys).
        # Harmless and quick when the disc has none.
        if ($family -eq 'ISO' -and $media -ne 'BD') {
            Write-Step 'Extracting DVD CSS keys (harmless if the disc has none)'
            $r = Invoke-Rd -RdArgs @('dvdkey', '--verbose', "--drive=$dl",
                                     "--image-path=$out", "--image-name=$discName") -LogPath $log
            $allLog += $r.Log
            if ($r.Code -ne 0) { Write-Info 'No CSS keys (not a protected DVD-Video). Fine.' }
            else { Write-Ok 'CSS keys stored alongside the ISO.' }
        }

        # ---------------- is anything actually damaged? ----------------
        # For a CD the authoritative test is whether redumper can split every track
        # without being forced. That also avoids chasing lead-in sectors that this
        # kind of drive can never read anyway. For DVD/BD the state map is enough.
        $needRefine = $true
        $preSplit = ''
        $forcedBuilt = $false
        $badStart = $st0.Bad
        $analysis = $null

        # Some discs - StarForce ones especially - change their write offset partway
        # through, sometimes hundreds of times. Without this, everything past the
        # first shift descrambles into noise and looks exactly like a dying drive.
        $splitExtra = @()
        $shiftSeen = ($allLog -match '(?i)offset shift detected')
        if (-not $shiftSeen) {
            # When continuing an old dump, pass 0 was skipped and $allLog is
            # empty - the evidence lives in the accumulated on-disk log. (The
            # flag is a no-op on a disc without shifts, so a stale match after
            # an -Overwrite of a different disc under the same name is safe.)
            try {
                if ((Get-Content -LiteralPath $log -Raw -Encoding UTF8 -ErrorAction Stop) -match '(?i)offset shift detected') {
                    $shiftSeen = $true
                }
            } catch { }
        }
        if ($shiftSeen) {
            Write-Warn2 'This disc changes its write offset partway through.'
            Write-Info  'Applying redumper offset-shift correction, or the rest would'
            Write-Info  'descramble into noise and look like a hardware fault.'
            $splitExtra += '--correct-offset-shift'
        }
        if ($family -eq 'CD') {
            Write-Step 'Checking whether every track already reads cleanly'
            $pa = @('split', '--verbose', '--overwrite') + $splitExtra +
                  @("--image-path=$out", "--image-name=$discName")
            $probe = Invoke-Rd -RdArgs $pa -LogPath $log
            $allLog += $probe.Log
            if ($probe.Code -eq 0) {
                $needRefine = $false; $preSplit = 'clean'; $badStart = 0
            }
            else {
                if ($splitExtra.Count -eq 0 -and $probe.Log -match '(?i)offset shift detected') {
                    # The shift can surface for the first time in split output -
                    # catch it before the forced split bakes noise into the image.
                    Write-Warn2 'The split detected a write-offset shift - correcting for it.'
                    $splitExtra += '--correct-offset-shift'
                }
                $n = Get-TrackErrorCount $probe.Log
                if ($n -ge 0) { $badStart = $n }

                # Build the image now so we can look at WHAT is wrong before
                # spending an hour re-reading sectors that may be unreadable by design.
                Write-Step 'Building the image so we can work out what this disc is'
                $fa = @('split', '--verbose', '--force-split', '--overwrite') + $splitExtra +
                      @("--image-path=$out", "--image-name=$discName")
                $fsp = Invoke-Rd -RdArgs $fa -LogPath $log
                $allLog += $fsp.Log
                if ($fsp.Code -eq 0) {
                    $forcedBuilt = $true
                    Write-Step 'Analysing the disc'
                    $analysis = Get-DiscAnalysis -Out $out -Name $discName -Family $family -Media $media
                    Show-Analysis $analysis
                    if ($analysis.Ok -and $analysis.Pattern) {
                        $v = $analysis.Pattern.Verdict
                        if ($v -eq 'PROTECTION' -or $v -eq 'LIKELY PROTECTION' -or $v -eq 'PREGAP') {
                            $needRefine = $false
                            $preSplit = 'forced'
                            Write-Ok 'Skipping the refine passes - re-reading these sectors cannot help.'
                        }
                    }
                }
            }
        } elseif ($st0.Known -and $st0.Bad -eq 0) {
            $needRefine = $false
            $badStart = 0
        }

        # ---------------- refine ----------------
        $passes = 0
        $refineChanged = $false
        if (-not $needRefine) {
            Write-Ok 'No damage found - skipping the refine passes.'
        } else {
            Write-Head ("DAMAGE FOUND - " + $badStart + " damaged sectors to re-read") 'Yellow'
            $speeds = $Tune.Speeds[$media].Refine
            $rl = Invoke-RefineLoop -DriveLetter $DriveObj.Letter -Out $out -Name $discName -Log $log `
                                    -BadSectors $badStart -SpeedList $speeds `
                                    -BudgetMin $Tune.RefineBudgetMin -MaxPasses $Tune.RefineMaxPasses `
                                    -FirstRetries $Tune.RefineFirstRetries -MaxRetries $Tune.RefineMaxRetries `
                                    -Extra $extra -Force:$ForceRefine
            $passes = $rl.Passes
            $refineChanged = [bool]$rl.Changed
            $allLog += $rl.Log
            if (-not $refineChanged -and $forcedBuilt) {
                # Refine recovered nothing, so the image built for the analysis
                # is still exactly right - no point descrambling it all again.
                Write-Info 'Refine changed nothing - keeping the image built during analysis.'
                $preSplit = 'forced'
            }
        }

        # ---------------- finish ----------------
        Write-Head 'FINISHING' 'Cyan'
        $fin = Complete-Dump -Out $out -Name $discName -Log $log -Family $family `
                             -PreSplit $preSplit -SplitExtra $splitExtra
        $allLog += $fin.Log
        if ($analysis -and (-not $needRefine -or -not $refineChanged)) {
            # nothing changed since we analysed, so reuse it
        } else {
            Write-Step 'Analysing the finished image'
            $analysis = Get-DiscAnalysis -Out $out -Name $discName -Family $family -Media $media
            Show-Analysis $analysis
        }
        if ($analysis -and $analysis.Ok -and $analysis.Files.Count -gt 0) {
            [void](Write-ContentsManifest -A $analysis -Out $out)
        }
        $st1 = Get-StateStats -Path $state -Out $out -Name $discName
        $badEnd = $st1.Bad
        if ($family -eq 'CD') {
            if ($fin.Split -eq 'clean') { $badEnd = 0 }
            else {
                $n = Get-TrackErrorCount $fin.Log
                # No track summary (split skipped via PreSplit, or it FAILED
                # outright): fall back to the probe's figure, never to the raw
                # .state count, which includes ~45k unreadable lead-in sectors.
                if ($n -lt 0) { $n = $badStart }
                if ($n -ge 0) { $badEnd = $n }
            }
        }

        # ------------- automatic pipeline: iso, hash check, read-back -------------
        $isoRes = $null; $hashRes = $null; $rbRes = $null

        if ($Tune.AlwaysMakeIso -and $family -eq 'CD') {
            Write-Step 'Making a double-clickable .iso'
            $isoRes = New-IsoFromBin -Out $out -Name $discName
            if ($isoRes.Made) {
                Write-Ok ((Split-Path $isoRes.Path -Leaf) + '  - mount it by double-clicking it')
            } else {
                Write-Info ('no .iso for this disc: ' + $isoRes.Reason)
            }
        }

        if ($Tune.VerifyHashesAfter) {
            Write-Step 'Checking the archive against its own hashes'
            $hashRes = Test-DumpHashes -Out $out -Name $discName
            if ($hashRes.Verified) {
                Write-Ok ('all ' + $hashRes.Checked + ' archived files match their recorded hashes.')
            } elseif ($hashRes.Checked -eq 0) {
                Write-Info 'nothing to check yet.'
            } else {
                Write-Err2 'archived files do NOT match their hashes:'
                foreach ($b in $hashRes.Bad) { Write-Host ('           ' + $b) -ForegroundColor Red }
            }
        }

        # SCSI errors from here on belong to the VERIFICATION read, not the
        # rip - snapshot the rip's tally so the report never double-counts a
        # damaged disc's errors or blames the archive for a flaky read-back.
        $scsiRip = $script:ScsiTally
        $script:ScsiTally = [pscustomobject]@{ Total = 0; Medium = 0; Hardware = 0; Other = 0 }
        if ($scsiRip.Total -eq 0) { $scsiRip = Get-ScsiErrorProfile $allLog }

        if ($Tune.ReadBackVerify -and (Test-DiscPresent $DriveObj.Letter)) {
            Write-Head 'READ-BACK VERIFY - reading the disc a second time' 'Cyan'
            Write-Info 'This is the strongest check there is, and it takes as long as the rip.'
            Write-Info 'Turn it off with: RIP.bat -NoReadBack'
            $rbRes = Invoke-ReadBackCheck -Out $out -Name $discName -Family $family `
                                          -DriveLetter $DriveObj.Letter -DumpExtra $extra
            Show-ReadBack $rbRes
        }
        $sw.Stop()

        $status = Get-DumpStatus -Family $family -Fin $fin -Analysis $analysis -BadIso $st1.Bad

        $build = 'redumper'
        if ($allLog -match '(?m)^redumper \(build: ([^)]+)\)') { $build = 'build ' + $Matches[1] }

        $rep = [pscustomobject]@{
            Name = $discName; Out = $out; Media = $media; Family = $family
            Drive = $DriveObj.Letter; DriveName = $DriveObj.Caption; Build = $build
            Finished = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
            Duration = ('{0:hh\:mm\:ss}' -f $sw.Elapsed)
            Passes = $passes; Split = $fin.Split
            BadStart = $badStart; BadEnd = $badEnd; SectorsTotal = $st1.Total
            Roms = @($fin.Roms); ErrorLines = @(Get-ErrorLines $allLog); Status = $status
            Analysis = $analysis; Iso = $isoRes; Hashes = $hashRes; ReadBack = $rbRes
            Scsi = $scsiRip
            # [C] Continue rewrites the SAME dump's paperwork - carry the
            # original rip's proof sections when this run did not remake them.
            Carry = $(if ($refineOnly) { Get-ReportProofBlocks $out } else { @{} })
        }
        [void](Write-DiscReport $rep)
        Update-Index -R $rep -Root $OutRoot

        Write-Host ''
        Write-Rule
        switch ($status) {
            'PERFECT'                { Write-Host ("   $discName  --  PERFECT DUMP") -ForegroundColor Green }
            'PROTECTED (as pressed)' { Write-Host ("   $discName  --  COMPLETE (copy protection, not damage)") -ForegroundColor Cyan }
            'COMPLETE except LBA 0'  { Write-Host ("   $discName  --  COMPLETE except LBA 0 (drive pre-gap limit)") -ForegroundColor Cyan }
            'COMPLETE (trailing only)' { Write-Host ("   $discName  --  COMPLETE (only unreachable trailing sectors missing - normal)") -ForegroundColor Cyan }
            'ERRORS REMAIN'          { Write-Host ("   $discName  --  USABLE, BUT SOME SECTORS ARE UNRECOVERABLE") -ForegroundColor Yellow }
            'SUSPECT (silent corruption)' { Write-Host ("   $discName  --  READ CLEANLY, BUT SOME SECTORS FAIL THEIR OWN CHECKSUM") -ForegroundColor Red }
            'INCOMPLETE (dump interrupted)' { Write-Host ("   $discName  --  INCOMPLETE - THE RIP WAS INTERRUPTED PARTWAY") -ForegroundColor Red }
            default                  { Write-Host ("   $discName  --  FAILED") -ForegroundColor Red }
        }
        if ($analysis -and $analysis.Ok -and -not $analysis.IsAudio -and $analysis.Mode1 -gt 0) {
            $proven = $analysis.Mode1 - $analysis.EdcBad
            Write-Host ("   proven : {0:N0} of {1:N0} sectors verified against the checksums pressed into the disc" -f $proven, $analysis.Sectors) -ForegroundColor Green
        }
        Write-Host ("   folder : $out") -ForegroundColor Gray
        if ($isoRes -and $isoRes.Made) {
            Write-Host ("   mount  : " + (Split-Path $isoRes.Path -Leaf)) -ForegroundColor Green
        }
        if ($hashRes -and $hashRes.Verified) {
            Write-Host '   checked: archive files match their recorded hashes' -ForegroundColor Green
        }
        if ($rbRes -and $rbRes.Ran) {
            if ($rbRes.Verified) {
                Write-Host '   proof  : a second independent read of the disc agreed exactly' -ForegroundColor Green
            } elseif ($rbRes.RealDiff -gt 0) {
                Write-Host ('   WARNING: ' + $rbRes.RealDiff + ' sectors differed between two reads - trust this image less') -ForegroundColor Red
            } elseif ($rbRes.OnlyNew -gt 0) {
                Write-Host ('   note   : a second read found ' + $rbRes.OnlyNew + ' more sectors - run RESCUE.bat') -ForegroundColor Yellow
            }
        }
        Write-Host ("   time   : " + ('{0:hh\:mm\:ss}' -f $sw.Elapsed)) -ForegroundColor Gray
        if ($status -eq 'PROTECTED (as pressed)') {
            Write-Host '   note   : those unreadable sectors are the copy protection doing its' -ForegroundColor Cyan
            Write-Host '            job. No drive can read them. This dump is complete.' -ForegroundColor Cyan
        }
        if ($status -eq 'ERRORS REMAIN') {
            Write-Host '   next   : put this disc in a DIFFERENT drive and run RESCUE.bat.' -ForegroundColor Yellow
            Write-Host '            Different drives fail on different sectors - it is the' -ForegroundColor Yellow
            Write-Host '            single biggest lever you have on a damaged disc.' -ForegroundColor Yellow
        }
        if ($status -like 'SUSPECT*') {
            Write-Host '   next   : some sectors read without any drive error but fail the' -ForegroundColor Red
            Write-Host '            checksum pressed onto the disc. Clean the disc and re-rip;' -ForegroundColor Red
            Write-Host '            if it happens again, the corruption is on the disc itself.' -ForegroundColor Red
        }
        if ($status -like 'INCOMPLETE*') {
            Write-Host '   next   : re-insert this disc, run RIP.bat with the same name and' -ForegroundColor Yellow
            Write-Host '            choose [C] Continue - it resumes exactly where the read stopped.' -ForegroundColor Yellow
        }
        Write-Rule
        $count++

        if (-not $NoEject) {
            $el = $DriveObj.Letter
            [void](Invoke-Rd -RdArgs @('eject', "--drive=$el") -LogPath $null)
        }
        $host.UI.RawUI.WindowTitle = 'Disc Archive'
        if ($Once) { return $count }
    }
    return $count
}

# =============================================================== RESCUE MODE ==
function Select-DumpFolder {
    param([string]$Root, [string]$WantName = '')
    if ($WantName) {
        $direct = Join-Path $Root $WantName
        $st = Get-ChildItem -LiteralPath $direct -Filter '*.state' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($st) {
            return [pscustomobject]@{
                Name = $WantName; Path = $direct
                Base = [System.IO.Path]::GetFileNameWithoutExtension($st.Name)
                Status = ''; When = (Get-Item -LiteralPath $direct).LastWriteTime
            }
        }
        Write-Err2 ("No dump named '$WantName' under $Root")
        return $null
    }
    $folders = @()
    foreach ($d in @(Get-ChildItem -LiteralPath $Root -Directory -ErrorAction SilentlyContinue)) {
        $st = Get-ChildItem -LiteralPath $d.FullName -Filter '*.state' -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $st) { continue }
        $status = ''
        $rp = Join-Path $d.FullName '_REPORT.txt'
        if (Test-Path -LiteralPath $rp) {
            $line = Get-Content -LiteralPath $rp -Encoding UTF8 | Where-Object { $_ -match '^\s*status\s*:' } | Select-Object -First 1
            if ($line) { $status = ($line -split ':', 2)[1].Trim() }
        }
        # a live rip outranks the stored status - a [C] Continue re-rip has a
        # stale report AND fresh writes at the same time
        if (Test-DumpActive $d.FullName) { $status = '(ripping right now)' }
        $folders += [pscustomobject]@{
            Name = $d.Name; Path = $d.FullName
            Base = [System.IO.Path]::GetFileNameWithoutExtension($st.Name)
            Status = $status; When = $d.LastWriteTime
        }
    }
    if ($folders.Count -eq 0) {
        Write-Err2 "No dumps found under $Root"
        return $null
    }
    # Damaged ones first - those are the ones you came here for.
    $folders = @($folders | Sort-Object @{ e = { if ($_.Status -like 'ERRORS*' -or $_.Status -like 'SUSPECT*' -or $_.Status -like 'INCOMPLETE*') { 0 } elseif ($_.Status -eq 'FAILED') { 1 } else { 2 } } }, @{ e = 'When'; Descending = $true })

    Write-Step 'Which dump do you want to work on?'
    for ($i = 0; $i -lt $folders.Count; $i++) {
        $col = 'Gray'
        if ($folders[$i].Status -like 'ERRORS*')     { $col = 'Yellow' }
        if ($folders[$i].Status -like 'SUSPECT*')    { $col = 'Red' }
        if ($folders[$i].Status -like 'INCOMPLETE*') { $col = 'Red' }
        if ($folders[$i].Status -eq 'FAILED')        { $col = 'Red' }
        if ($folders[$i].Status -like 'PROTECTED*' -or $folders[$i].Status -like 'COMPLETE*') { $col = 'Cyan' }
        if ($folders[$i].Status -eq '(ripping right now)') { $col = 'White' }
        if ($folders[$i].Status -eq 'PERFECT')       { $col = 'DarkGreen' }
        Write-Host ("     [{0,2}] {1,-52} {2}" -f ($i + 1), $folders[$i].Name, $folders[$i].Status) -ForegroundColor $col
    }
    Write-Host ''
    $sel = Read-Host '  Number (blank = cancel)'
    if (-not $sel) { return $null }
    $n = 0
    if (-not [int]::TryParse($sel.Trim(), [ref]$n)) { return $null }
    if ($n -lt 1 -or $n -gt $folders.Count) { return $null }
    $pick = $folders[$n - 1]
    if ($pick.Status -eq '(ripping right now)') {
        Write-Warn2 'That dump looks like it is being ripped RIGHT NOW - working on it from'
        Write-Warn2 'two sides at once would fight the live rip for its files.'
        $c = Read-Choice -Prompt 'Really use it? [Y/N]:' -Keys 'YN' -Default 'N'
        if ($c -ne 'Y') { return $null }
    }
    return $pick
}

function Invoke-RescueMode {
    param([string]$OutRoot)
    Write-Head 'RESCUE - slow, stubborn, merges into an existing dump' 'Yellow'
    Write-Info 'Best used with the SAME disc in a DIFFERENT drive.'
    Write-Info 'redumper merges whatever the new drive manages to read into the dump.'
    Write-Info 'It never destroys good data, so run it as often as you like.'

    $f = Select-DumpFolder -Root $OutRoot -WantName $Name
    if (-not $f) { return }

    $drv = Resolve-OpticalDrive -Preferred $Drive
    if (-not $drv) { Write-Err2 'No optical drive found.'; return }
    Write-Info ('Using drive ' + $drv.Letter + '  ' + $drv.Caption)
    Set-DriveArgs $drv
    if (-not (Wait-ForDisc $drv.Letter)) { return }

    $log = Join-Path $f.Path ($f.Base + '.log')
    $state = Join-Path $f.Path ($f.Base + '.state')
    $family = Resolve-DumpFamily -Out $f.Path -Name $f.Base
    if ($family -eq 'UNKNOWN') {
        Write-Err2 'This dump has no image file redumper can work from (.scram/.iso missing).'
        Write-Info  'Nothing to rescue - a redump from the disc is the only way forward.'
        Pause-Here; return
    }
    # 'ISO' cannot tell a DVD from a BD - the stored report can.
    $media = Get-ReportMedia $f.Path
    if (-not $media) { $media = 'UNKNOWN' }   # family tokens (ISO) never enter the media vocabulary
    $stBefore = Get-StateStats -Path $state -Out $f.Path -Name $f.Base
    $before = $stBefore.Bad

    # The accumulated log knows two things the state file cannot tell us:
    # whether this disc needs the offset-shift correction on every split, and
    # the REAL data-track error count (the raw .state count also includes the
    # ~45k lead-in sectors no ordinary drive can read).
    $splitExtra = @()
    $prevLog = ''
    try { $prevLog = Get-Content -LiteralPath $log -Raw -Encoding UTF8 -ErrorAction Stop } catch { }
    if ($prevLog -match '(?i)offset shift detected') {
        Write-Warn2 'This disc changes its write offset partway through - correcting for it.'
        $splitExtra += '--correct-offset-shift'
    }
    # 'Before' must equal the figure the previous report already published -
    # inventing a different one makes the rescue claim gains it never made.
    # (The accumulated log's track summaries can carry stale figures from
    # older splits, which Get-TrackErrorCount's own contract warns about.)
    $prevBad = ''
    try {
        $rpOld = Join-Path $f.Path '_REPORT.txt'
        if (Test-Path -LiteralPath $rpOld) {
            foreach ($l in (Get-Content -LiteralPath $rpOld -Encoding UTF8)) {
                if ($l -match 'sectors flagged bad in \.state\s*:\s*\S+\s*->\s*(\d+)') { $prevBad = $Matches[1] }
            }
        }
    } catch { }
    if ($prevBad -ne '') { $before = [long]$prevBad }
    elseif ($family -eq 'CD') {
        $n = Get-TrackErrorCount $prevLog
        if ($n -ge 0) { $before = $n }
    }

    Write-Host ''
    Write-Info ("$($f.Base): $before sectors currently flagged bad.")
    Write-Info ("Up to $($Tune.RescueMaxPasses) passes at speed 1, retries sized to fit $($Tune.RescueBudgetMin) minutes.")
    Write-Info 'It stops early by itself once two passes in a row gain nothing.'
    Pause-Here 'Press any key to start (or close this window to cancel).'

    $script:ScsiTally = [pscustomobject]@{ Total = 0; Medium = 0; Hardware = 0; Other = 0 }
    $script:RdErrNoteShown = $false
    $script:RdNoteShown = @{}
    $script:RdSectorCount = [long]0
    $speeds = @(1)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $sub = ($family -eq 'CD')
    $rx = @()
    if ($AutoDetectDrive) { $rx += '--auto-detect' }
    $rl = Invoke-RefineLoop -DriveLetter $drv.Letter -Out $f.Path -Name $f.Base -Log $log `
                            -BadSectors $before -SpeedList $speeds `
                            -BudgetMin $Tune.RescueBudgetMin -MaxPasses $Tune.RescueMaxPasses `
                            -FirstRetries $Tune.RescueFirstRetries -MaxRetries $Tune.RescueMaxRetries `
                            -Subchannel:$sub -Force:$ForceRefine -Extra $rx

    Write-Head 'RE-FINISHING' 'Cyan'
    $fin = Complete-Dump -Out $f.Path -Name $f.Base -Log $log -Family $family -SplitExtra $splitExtra
    # The convenience .iso is built FROM the .bin - after a rescue rewrote the
    # bin, a stale mountable copy would hand out pre-rescue filler as if good.
    $isoRes = $null
    if ($family -eq 'CD' -and (Test-Path -LiteralPath (Join-Path $f.Path ($f.Base + ' (mountable).iso')))) {
        Write-Step 'Refreshing the double-clickable .iso'
        $isoRes = New-IsoFromBin -Out $f.Path -Name $f.Base
        if (-not $isoRes.Made) {
            Remove-Item -LiteralPath (Join-Path $f.Path ($f.Base + ' (mountable).iso')) -Force -ErrorAction SilentlyContinue
            Write-Warn2 ('stale mountable .iso removed (rebuild refused: ' + $isoRes.Reason + ')')
        }
    }
    Write-Step 'Analysing the finished image'
    $analysis = Get-DiscAnalysis -Out $f.Path -Name $f.Base -Family $family -Media $media
    Show-Analysis $analysis
    if ($analysis -and $analysis.Ok -and $analysis.Files.Count -gt 0) {
        [void](Write-ContentsManifest -A $analysis -Out $f.Path)
    }
    $sw.Stop()
    $stAfter = Get-StateStats -Path $state -Out $f.Path -Name $f.Base
    $after = $stAfter.Bad
    if ($family -eq 'CD') {
        if ($fin.Split -eq 'clean') { $after = 0 }
        else {
            $n = Get-TrackErrorCount $fin.Log
            if ($n -ge 0) { $after = $n } else { $after = $before }
        }
    }

    $status = Get-DumpStatus -Family $family -Fin $fin -Analysis $analysis -BadIso $stAfter.Bad

    # Fresh archive check here too - Rescue re-split and re-hashed, so the
    # report must carry today's verdict, not yesterday's carried one.
    Write-Step 'Checking the archive against its own hashes'
    $hashRes = Test-DumpHashes -Out $f.Path -Name $f.Base
    if ($hashRes.Verified) {
        Write-Ok ('all ' + $hashRes.Checked + ' archived files match their recorded hashes.')
    } elseif ($hashRes.Checked -eq 0) {
        Write-Info 'nothing to check yet.'
    } else {
        Write-Err2 'archived files do NOT match their hashes:'
        foreach ($b in $hashRes.Bad) { Write-Host ('           ' + $b) -ForegroundColor Red }
    }

    $rep = [pscustomobject]@{
        Name = $f.Base; Out = $f.Path; Media = $media; Family = $family
        Drive = $drv.Letter; DriveName = $drv.Caption; Build = $script:Build
        Finished = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        Duration = ('{0:hh\:mm\:ss}' -f $sw.Elapsed)
        Passes = $rl.Passes; Split = $fin.Split
        BadStart = $before; BadEnd = $after; SectorsTotal = $stAfter.Total
        Roms = @($fin.Roms); ErrorLines = @(Get-ErrorLines ($rl.Log + $fin.Log)); Status = $status
        Analysis = $analysis; Iso = $isoRes; Hashes = $hashRes
        Scsi = $(if ($script:ScsiTally.Total -gt 0) { $script:ScsiTally } else { Get-ScsiErrorProfile ($rl.Log + $fin.Log) })
        Carry = (Get-ReportProofBlocks $f.Path)
    }
    [void](Write-DiscReport $rep)
    Update-Index -R $rep -Root $OutRoot

    Write-Host ''
    Write-Rule
    # The closing lines speak with the SAME voice as the status just written
    # into the report - never a cheerful sentence above a grim status line.
    switch ($status) {
        'PERFECT'                { Write-Host ("   " + $f.Base + "  --  PERFECT DUMP") -ForegroundColor Green }
        'PROTECTED (as pressed)' { Write-Host ("   " + $f.Base + "  --  COMPLETE (copy protection, not damage)") -ForegroundColor Cyan }
        'COMPLETE except LBA 0'  { Write-Host ("   " + $f.Base + "  --  COMPLETE except LBA 0 (drive pre-gap limit)") -ForegroundColor Cyan }
        'COMPLETE (trailing only)' { Write-Host ("   " + $f.Base + "  --  COMPLETE (only unreachable trailing sectors missing - normal)") -ForegroundColor Cyan }
        'SUSPECT (silent corruption)' { Write-Host ("   " + $f.Base + "  --  READ CLEANLY, BUT SOME SECTORS FAIL THEIR OWN CHECKSUM") -ForegroundColor Red }
        'INCOMPLETE (dump interrupted)' { Write-Host ("   " + $f.Base + "  --  INCOMPLETE - re-insert the disc and choose [C] Continue") -ForegroundColor Red }
        'ERRORS REMAIN'          { Write-Host ("   " + $f.Base + "  --  USABLE, BUT SOME SECTORS ARE UNRECOVERABLE") -ForegroundColor Yellow }
        default                  { Write-Host ("   " + $f.Base + "  --  FAILED (the split could not produce an image)") -ForegroundColor Red }
    }
    Write-Host ("   bad sectors: $before  ->  $after") -ForegroundColor Cyan
    if ($status -eq 'PERFECT' -or $status -like 'PROTECTED*' -or $status -like 'COMPLETE*') {
        if ($before -gt $after) { Write-Host '   This drive recovered everything that was left. The dump is complete.' -ForegroundColor Green }
        else { Write-Host '   Nothing left to recover. This dump is complete.' -ForegroundColor Green }
    } elseif ($status -like 'INCOMPLETE*') {
        Write-Host '   The dump itself is unfinished - run RIP.bat with the same name and' -ForegroundColor Yellow
        Write-Host '   choose [C] Continue before rescuing anything.' -ForegroundColor Yellow
    } elseif ($status -like 'SUSPECT*') {
        Write-Host '   Clean the disc and re-rip - if it recurs, the corruption is on the disc.' -ForegroundColor Red
    } elseif ($after -lt $before) {
        Write-Host '   This drive recovered sectors the previous one could not.' -ForegroundColor Green
        Write-Host '   Worth trying yet another drive - the gains keep coming.' -ForegroundColor Green
    } else {
        Write-Host '   No change - this drive has nothing more to give.' -ForegroundColor Yellow
        Write-Host '   Try a different drive, or clean/resurface the disc.' -ForegroundColor Yellow
    }
    Write-Rule
    Pause-Here
}

# ================================================================== ISO MODE ==
# Windows mounts .iso by double-clicking it but cannot mount .bin/.cue. For a
# plain single-track data CD the two hold the same files, so make an .iso the
# archive can be browsed from without installing anything.
function Invoke-IsoMode {
    param([string]$OutRoot)
    Write-Head 'MAKE ISO - a double-clickable copy of a data CD' 'Cyan'
    Write-Info 'Windows can mount .iso on its own; it cannot mount .bin/.cue.'
    Write-Info 'The .bin stays exactly as it is - this only adds a convenience copy.'

    $f = Select-DumpFolder -Root $OutRoot -WantName $Name
    if (-not $f) { return }

    $bin = Join-Path $f.Path ($f.Base + '.bin')
    $iso = Join-Path $f.Path ($f.Base + '.iso')
    if (-not (Test-Path -LiteralPath $bin)) {
        if (Test-Path -LiteralPath $iso) {
            Write-Ok 'This dump is already an .iso - Windows can mount it as-is.'
        } else {
            Write-Err2 'No .bin found. Run FINISH.bat on this dump first.'
        }
        Pause-Here; return
    }

    # New-IsoFromBin enforces the whole track-layout policy itself (single
    # MODE1 track, cue present and parseable) and refuses with a reason -
    # no need to duplicate those checks here.
    Write-Step 'Converting'
    $r = New-IsoFromBin -Out $f.Path -Name $f.Base
    Write-Host ''
    Write-Rule
    if ($r.Made) {
        Write-Host ('   wrote ' + $r.Sectors + ' sectors  (' + [math]::Round(($r.Sectors * 2048) / 1GB, 2) + ' GB)') -ForegroundColor Gray
        if ($r.Filler -gt 0) {
            Write-Host ('   ' + $r.Filler + ' of those were unreadable on the disc and hold filler.') -ForegroundColor Yellow
        }
        Write-Host ''
        Write-Host ('   ' + (Split-Path $r.Path -Leaf)) -ForegroundColor Green
        Write-Host '   Double-click it in Explorer to mount it as a drive letter.' -ForegroundColor Green
    } else {
        Write-Err2 ('No .iso made: ' + $r.Reason)
        Write-Info  'Mount the .cue with WinCDEmu instead - it handles audio tracks.'
    }
    Write-Rule
    Pause-Here
}

# ============================================================= REVERIFY MODE ==
# Read the physical disc a second time, independently, and compare it against
# the archived image sector by sector. The EDC check proves the bytes match the
# disc's own checksums; this proves the drive reads the same thing twice.
function Invoke-ReverifyMode {
    param([string]$OutRoot)
    Write-Head 'READ-BACK VERIFY - re-read the disc and compare with the archive' 'Cyan'
    Write-Info 'This dumps the disc a SECOND time and compares the two reads.'
    Write-Info 'It catches a drive that misreads the same sectors consistently -'
    Write-Info 'the one failure a checksum test on a single read cannot see.'
    Write-Info 'It is a full re-read, so budget about as long as the original rip.'

    $f = Select-DumpFolder -Root $OutRoot -WantName $Name
    if (-not $f) { return }

    $family = Resolve-DumpFamily -Out $f.Path -Name $f.Base
    if ($family -eq 'UNKNOWN') { Write-Err2 'That folder has no image to compare against.'; Pause-Here; return }

    $drv = Resolve-OpticalDrive -Preferred $Drive
    if (-not $drv) { Write-Err2 'No optical drive found.'; Pause-Here; return }
    Write-Info ('Using drive ' + $drv.Letter + '  ' + $drv.Caption)
    Set-DriveArgs $drv
    Write-Warn2 ('Put THE SAME disc in the drive: ' + $f.Base)
    if (-not (Wait-ForDisc $drv.Letter)) { return }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    Write-Head 'SECOND READ' 'Cyan'
    # the second read deserves the same drive flags as the first one got
    $rx = @()
    if ($AutoDetectDrive) { $rx += '--auto-detect' }
    if ($LbaEndBySubcode) { $rx += '--lba-end-by-subcode' }
    $rb = Invoke-ReadBackCheck -Out $f.Path -Name $f.Base -Family $family -DriveLetter $drv.Letter -DumpExtra $rx
    $sw.Stop()

    Write-Host ''
    Write-Rule
    Show-ReadBack $rb
    Write-Host ('   time: ' + $sw.Elapsed.ToString('hh\:mm\:ss')) -ForegroundColor DarkGray
    Write-Rule
    Pause-Here
}

# =============================================================== FINISH MODE ==
# Split / hash / report an existing dump without touching the drive. Useful when
# refining was stopped early, or when you want the paperwork regenerated.
function Invoke-FinishMode {
    param([string]$OutRoot)
    Write-Head 'FINISH - split, hash and report an existing dump' 'Cyan'
    Write-Info 'No disc needed. This only reads what is already on your hard drive.'

    $f = Select-DumpFolder -Root $OutRoot -WantName $Name
    if (-not $f) { return }

    $log = Join-Path $f.Path ($f.Base + '.log')
    $state = Join-Path $f.Path ($f.Base + '.state')
    $family = Resolve-DumpFamily -Out $f.Path -Name $f.Base
    if ($family -eq 'UNKNOWN') {
        Write-Err2 'This dump has no image file redumper can work from (.scram/.iso missing).'
        Write-Info  'Nothing to finish - and rewriting the report would replace good numbers'
        Write-Info  'with garbage. Restore the image file (or redump) first.'
        Pause-Here; return
    }
    # 'ISO' cannot tell a DVD from a BD - the stored report can (read it before
    # the new report overwrites it).
    $media = Get-ReportMedia $f.Path
    if (-not $media) { $media = 'UNKNOWN' }   # family tokens (ISO) never enter the media vocabulary
    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    $splitExtra = @()
    try {
        $prev = Get-Content -LiteralPath $log -Raw -Encoding UTF8 -ErrorAction Stop
        if ($prev -match '(?i)offset shift detected') {
            Write-Warn2 'This disc changes its write offset partway through - correcting for it.'
            $splitExtra += '--correct-offset-shift'
        }
    } catch { }
    $fin = Complete-Dump -Out $f.Path -Name $f.Base -Log $log -Family $family -SplitExtra $splitExtra
    Write-Step 'Analysing the finished image'
    $analysis = Get-DiscAnalysis -Out $f.Path -Name $f.Base -Family $family -Media $media
    Show-Analysis $analysis
    if ($analysis -and $analysis.Ok -and $analysis.Files.Count -gt 0) {
        [void](Write-ContentsManifest -A $analysis -Out $f.Path)
    }
    $st = Get-StateStats -Path $state -Out $f.Path -Name $f.Base

    # Re-prove the archive against its own hashes instead of carrying the old
    # report's verdict forward: FINISH just re-ran 'redumper hash', so a fresh
    # comparison is cheap truth, and a stale FAILED line is a standing lie.
    Write-Step 'Checking the archive against its own hashes'
    $hashRes = Test-DumpHashes -Out $f.Path -Name $f.Base
    if ($hashRes.Verified) {
        Write-Ok ('all ' + $hashRes.Checked + ' archived files match their recorded hashes.')
    } elseif ($hashRes.Checked -eq 0) {
        Write-Info 'nothing to check yet.'
    } else {
        Write-Err2 'archived files do NOT match their hashes:'
        foreach ($b in $hashRes.Bad) { Write-Host ('           ' + $b) -ForegroundColor Red }
    }
    $sw.Stop()

    $bad = $st.Bad
    if ($family -eq 'CD') {
        if ($fin.Split -eq 'clean') { $bad = 0 }
        else {
            $n = Get-TrackErrorCount $fin.Log
            if ($n -lt 0) {
                # no track summary in this run: prefer the figure the previous
                # report published over the raw lead-in-inflated .state count
                try {
                    foreach ($l in (Get-Content -LiteralPath (Join-Path $f.Path '_REPORT.txt') -Encoding UTF8 -ErrorAction Stop)) {
                        if ($l -match 'sectors flagged bad in \.state\s*:\s*\S+\s*->\s*(\d+)') { $n = [long]$Matches[1] }
                    }
                } catch { }
            }
            if ($n -ge 0) { $bad = $n }
        }
    }
    $status = Get-DumpStatus -Family $family -Fin $fin -Analysis $analysis -BadIso $bad

    $rep = [pscustomobject]@{
        Name = $f.Base; Out = $f.Path; Media = $media; Family = $family
        Drive = '-'; DriveName = '(finished from disk)'; Build = $script:Build
        Finished = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        Duration = ('{0:hh\:mm\:ss}' -f $sw.Elapsed)
        Passes = 0; Split = $fin.Split
        BadStart = $bad; BadEnd = $bad; SectorsTotal = $st.Total
        Roms = @($fin.Roms); ErrorLines = @(Get-ErrorLines $fin.Log); Status = $status
        Analysis = $analysis; Hashes = $hashRes; Carry = (Get-ReportProofBlocks $f.Path)
    }
    [void](Write-DiscReport $rep)
    Update-Index -R $rep -Root $OutRoot

    Write-Host ''
    Write-Rule
    switch ($status) {
        'PERFECT'                { Write-Host ("   " + $f.Base + "  --  PERFECT DUMP") -ForegroundColor Green }
        'PROTECTED (as pressed)' { Write-Host ("   " + $f.Base + "  --  COMPLETE (" + $bad + " sectors are copy protection, not damage)") -ForegroundColor Cyan }
        'COMPLETE except LBA 0'  { Write-Host ("   " + $f.Base + "  --  COMPLETE except LBA 0 (drive pre-gap limit)") -ForegroundColor Cyan }
        'COMPLETE (trailing only)' { Write-Host ("   " + $f.Base + "  --  COMPLETE (only unreachable trailing sectors missing - normal)") -ForegroundColor Cyan }
        'ERRORS REMAIN'          { Write-Host ("   " + $f.Base + "  --  USABLE, " + $bad + " SECTORS UNRECOVERABLE") -ForegroundColor Yellow }
        'SUSPECT (silent corruption)' { Write-Host ("   " + $f.Base + "  --  READ CLEANLY, BUT SOME SECTORS FAIL THEIR OWN CHECKSUM") -ForegroundColor Red }
        'INCOMPLETE (dump interrupted)' { Write-Host ("   " + $f.Base + "  --  INCOMPLETE - re-insert the disc and choose [C] Continue") -ForegroundColor Red }
        default                  { Write-Host ("   " + $f.Base + "  --  FAILED") -ForegroundColor Red }
    }
    Write-Host ("   folder : " + $f.Path) -ForegroundColor Gray
    Write-Rule
    Pause-Here
}

# ============================================================== ANALYZE MODE ==
# Re-run the disc analysis over dumps ALREADY on disk - no disc, no drive, no
# re-ripping. Each dump gets its _CONTENTS.txt manifest written and the full
# current analysis shown: mastering date, DVD-Video recognition, damage
# verdict, files hit, physical damage geometry. Existing _REPORT.txt files
# are left untouched - they hold proof lines (hash check, read-back) that
# only a real rip can produce, and a re-scan must never overwrite evidence.
function Invoke-AnalyzeMode {
    param([string]$OutRoot)
    Write-Head 'ANALYZE - re-scan existing dumps with the current analysis' 'Cyan'
    Write-Info 'Reads only from your hard drive. Nothing is re-ripped, and nothing is'
    Write-Info 'overwritten except each dump''s _CONTENTS.txt manifest.'

    $dirs = @(Get-ChildItem -LiteralPath $OutRoot -Directory -ErrorAction SilentlyContinue)
    if ($Name) { $dirs = @($dirs | Where-Object { $_.Name -eq $Name }) }
    if ($dirs.Count -eq 0) { Write-Err2 "Nothing under $OutRoot"; Pause-Here; return }

    $done = 0; $skipped = 0; $partials = 0; $identityFlags = 0
    foreach ($d in $dirs) {
        $base = ''
        $st = Get-ChildItem -LiteralPath $d.FullName -Filter '*.state' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($st) { $base = [System.IO.Path]::GetFileNameWithoutExtension($st.Name) }
        else {
            # a dump without a .state can still be analysed from its image
            $img = Get-ChildItem -LiteralPath $d.FullName -ErrorAction SilentlyContinue |
                   Where-Object { $_.Extension -match '^\.(bin|iso)$' } | Select-Object -First 1
            if ($img) { $base = ([System.IO.Path]::GetFileNameWithoutExtension($img.Name) -replace ' \(Track \d+\)$', '') }
        }
        if (-not $base) { $skipped++; continue }
        $family = Resolve-DumpFamily -Out $d.FullName -Name $base
        if ($family -eq 'UNKNOWN') { $skipped++; continue }

        Write-Head $d.Name 'DarkCyan'
        $analysis = Get-DiscAnalysis -Out $d.FullName -Name $base -Family $family -Media (Get-ReportMedia $d.FullName)
        # forensic pass: has any OTHER disc ever been dumped under this name?
        $ident = Test-LogIdentity $d.FullName
        if ($ident.Flags.Count -gt 0) {
            $identityFlags++
            Write-Warn2 'LOG FORENSICS: this folder''s history describes MORE THAN ONE disc:'
            foreach ($fl in $ident.Flags) { Write-Host ('     ' + $fl) -ForegroundColor Red }
            Write-Host '     A different disc may have been dumped under this name at some point -' -ForegroundColor Red
            Write-Host '     the CURRENT image is whichever disc was read last. Investigate.' -ForegroundColor Red
        }
        if ($analysis.Ok) {
            Show-Analysis $analysis
            if ($analysis.Partial) { $partials++ }
            if ($analysis.Files.Count -gt 0) {
                $mp = Write-ContentsManifest -A $analysis -Out $d.FullName
                if ($mp) { Write-Ok ('contents manifest: ' + (Split-Path $mp -Leaf)) }
            } elseif ($analysis.IsAudio) {
                Write-Info 'audio disc - no file list to write.'
            } else {
                Write-Info 'no readable ISO9660 file list on this one - no manifest.'
            }
            $done++
        } else {
            Write-Warn2 'no analysable image in this folder - skipped.'
            $skipped++
        }
    }
    Write-Host ''
    Write-Rule
    Write-Host ("   analysed : $done    skipped : $skipped") -ForegroundColor Cyan
    if ($identityFlags -eq 0) {
        Write-Host '   forensics: every log history describes exactly one disc. No name was' -ForegroundColor Green
        Write-Host '              ever reused for a different disc.' -ForegroundColor Green
    } else {
        Write-Host ("   FORENSICS: $identityFlags folder(s) show MORE THAN ONE disc identity - see above.") -ForegroundColor Red
    }
    if ($partials -gt 0) {
        Write-Host ("   PARTIAL  : $partials dump(s) were interrupted partway and are missing sectors.") -ForegroundColor Red
        Write-Host '              Re-insert those discs and choose [C] Continue to finish them.' -ForegroundColor Yellow
    }
    Write-Rule
    Pause-Here
}

# =============================================================== VERIFY MODE ==
function Invoke-VerifyMode {
    param([string]$OutRoot)
    Write-Head 'VERIFY - re-hash the archive against its stored .dat files' 'Cyan'
    Write-Info 'This reads from your hard drive only. No disc needed. Rot happens.'

    $dirs = @(Get-ChildItem -LiteralPath $OutRoot -Directory -ErrorAction SilentlyContinue)
    if ($dirs.Count -eq 0) { Write-Err2 "Nothing under $OutRoot"; Pause-Here; return }

    $okCount = 0; $badCount = 0; $skipCount = 0
    foreach ($d in $dirs) {
        $dat = Get-ChildItem -LiteralPath $d.FullName -Filter '*.dat' -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $dat) { $skipCount++; continue }
        $base = [System.IO.Path]::GetFileNameWithoutExtension($dat.Name)
        $chk = Test-DumpHashes -Out $d.FullName -Name $base
        if ($chk.Checked -eq 0) { $skipCount++; continue }
        $bad = @($chk.Bad)
        if ($bad.Count -eq 0) {
            Write-Host ("  [ok]   " + $d.Name) -ForegroundColor Green
            $okCount++
        } else {
            Write-Host ("  [BAD]  " + $d.Name) -ForegroundColor Red
            foreach ($b in $bad) { Write-Host ("           " + $b) -ForegroundColor Red }
            $badCount++
        }
    }
    Write-Host ''
    Write-Rule
    Write-Host ("   verified ok : $okCount") -ForegroundColor Green
    Write-Host ("   corrupted   : $badCount") -ForegroundColor $(if ($badCount) { 'Red' } else { 'Gray' })
    Write-Host ("   no .dat yet : $skipCount") -ForegroundColor Gray
    Write-Rule
    Pause-Here
}

# ================================================================ INDEX MODE ==
function Invoke-IndexMode {
    param([string]$OutRoot, [switch]$Quiet)
    Write-Head 'ARCHIVE INDEX' 'Cyan'
    $csv = Join-Path $OutRoot '_ARCHIVE-INDEX.csv'

    # The rebuild must emit the SAME columns Update-Index appends, or every
    # session-end rebuild strips data out of the index. Reports carry most of
    # it; whatever they lack is kept from the existing CSV row for that folder.
    $known = @{}
    if (Test-Path -LiteralPath $csv) {
        foreach ($old in @(Import-Csv -LiteralPath $csv -Encoding UTF8 -ErrorAction SilentlyContinue)) {
            if ($old.Folder) { $known[('' + $old.Folder)] = $old }
        }
    }

    $rows = New-Object System.Collections.Generic.List[object]
    $extras = @{}
    $shaMap = @{}
    foreach ($d in @(Get-ChildItem -LiteralPath $OutRoot -Directory -ErrorAction SilentlyContinue)) {
        $rp = Join-Path $d.FullName '_REPORT.txt'
        $status = '(no report)'
        $media = ''; $when = $d.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss'); $bad = ''
        $prot = ''; $hyb = ''; $split = ''; $dur = ''
        $loc = ''; $locBar = ''; $filesHit = ''; $rev = 0; $dmg = ''
        if (Test-Path -LiteralPath $rp) {
            foreach ($l in (Get-Content -LiteralPath $rp -Encoding UTF8)) {
                if ($l -match '^\s*status\s*:\s*(.+)$')     { $status = $Matches[1].Trim() }
                if ($l -match '^\s*media\s*:\s*(\S+)')      { $media = $Matches[1].Trim() }
                if ($l -match '^\s*finished\s*:\s*(.+)$')   { $when = $Matches[1].Trim() }
                if ($l -match '^\s*duration\s*:\s*(.+)$')   { $dur = $Matches[1].Trim() }
                if ($l -match '^\s*split\s*:\s*(.+)$')      { $split = $Matches[1].Trim() }
                if ($l -match '^\s*protection\s*:\s*(.+)$') { $prot = $Matches[1].Trim() }
                if ($l -match '^\s*HYBRID\b')               { $hyb = 'Mac+PC' }
                if ($l -match 'sectors flagged bad in \.state\s*:\s*\S+\s*->\s*(\d+)') { $bad = $Matches[1] }
                if ($l -match '^\s*location\s*:\s*(.+)$')   { $loc = $Matches[1].Trim() }
                if ($l -match '^\s*hub \[([^\]]*)\] edge')  { $locBar = $Matches[1] }
                if ($l -match '^\s*files hit\s*:\s*(\d+|NONE)') { $filesHit = $Matches[1] }
                if ($l -match '^\s*report rev\s*:\s*(\d+)') { $rev = [int]$Matches[1] }
                if ($l -match '^\s*damage total\s*:\s*(.+)$') { $dmg = $Matches[1].Trim() }
            }
        }
        $extras[$d.FullName] = @{ Loc = $loc; Bar = $locBar; FilesHit = $filesHit; Rev = $rev; Dmg = $dmg }
        # A live rip outranks whatever an old report says - a [C] Continue
        # re-rip has a stale report AND fresh writes at the same time.
        if (Test-DumpActive $d.FullName) { $status = '(ripping right now)' }
        # image hash, for spotting the same disc ripped under two names
        $datF = Get-ChildItem -LiteralPath $d.FullName -Filter '*.dat' -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($datF) {
            try {
                $m = [regex]::Match((Get-Content -LiteralPath $datF.FullName -Raw -Encoding UTF8), 'sha1="([0-9a-fA-F]{40})"')
                if ($m.Success) {
                    $sha = $m.Groups[1].Value.ToLower()
                    if (-not $shaMap.ContainsKey($sha)) { $shaMap[$sha] = @() }
                    $shaMap[$sha] += $d.Name
                }
            } catch { }
        }
        $prev = $known[$d.FullName]
        if ($prev) {
            if (-not $prot -and $prev.Protection) { $prot = '' + $prev.Protection }
            if (-not $hyb -and $prev.Hybrid)      { $hyb = '' + $prev.Hybrid }
            if (-not $split -and $prev.Split)     { $split = '' + $prev.Split }
            if (-not $dur -and $prev.Duration)    { $dur = '' + $prev.Duration }
        }
        $size = 0
        try { $size = (Get-ChildItem -LiteralPath $d.FullName -File -Recurse -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum } catch { }
        [void]$rows.Add([pscustomobject]@{
            Date = $when; Name = $d.Name; Status = $status; Media = $media
            Protection = $prot; Hybrid = $hyb; BadSectors = $bad
            SizeGB = [math]::Round(($size / 1GB), 2); Split = $split; Duration = $dur
            Folder = $d.FullName
        })
    }
    if ($rows.Count -eq 0) { Write-Err2 "Nothing under $OutRoot"; Pause-Here; return }

    $rows = @($rows | Sort-Object Date -Descending)

    # ---- grouped display: the workbench view ----
    # Discs needing hands-on attention come first, each with its damage
    # location bar so you can see WHERE on the disc the trouble sits before
    # you even pick it up.
    $secRescue = @(); $secIncomplete = @(); $secSuspect = @(); $secFailed = @(); $secDone = @(); $secPerfect = @(); $secOther = @()
    foreach ($r in $rows) {
        if     ($r.Status -like 'INCOMPLETE*')                            { $secIncomplete += $r }
        elseif ($r.Status -like 'SUSPECT*')                               { $secSuspect += $r }
        elseif ($r.Status -like 'FAILED*')                                { $secFailed += $r }
        elseif ($r.Status -like 'ERRORS*')                                { $secRescue += $r }
        elseif ($r.Status -like 'PROTECTED*' -or $r.Status -like 'COMPLETE*') { $secDone += $r }
        elseif ($r.Status -like 'PERFECT*')                               { $secPerfect += $r }
        else                                                              { $secOther += $r }
    }
    $rowLine = {
        param($r, [string]$Color)
        Write-Host ("  {0,-46} {1,-8} {2,7} GB  {3}" -f
            $(if ($r.Name.Length -gt 46) { $r.Name.Substring(0, 45) + '~' } else { $r.Name }),
            $r.Media, $r.SizeGB, $r.Status) -ForegroundColor $Color
    }
    if ($secRescue.Count -gt 0) {
        Write-Host ''
        Write-Host '  --- NEEDS RESCUE - real damage; a DIFFERENT drive is the big lever ----' -ForegroundColor Yellow
        foreach ($r in $secRescue) {
            & $rowLine $r 'Yellow'
            $x = $extras[$r.Folder]
            $detail = @()
            if ($x -and $x.Dmg) { $detail += ('damage: ' + $x.Dmg) }
            elseif ($r.BadSectors) { $detail += ($r.BadSectors + ' bad sectors') }
            if ($x -and $x.FilesHit) {
                if ($x.FilesHit -eq 'NONE') { $detail += 'no files hit - all complete' }
                else { $detail += ($x.FilesHit + ' file(s) hit') }
            }
            if ($detail.Count -gt 0) { Write-Host ('      ' + ($detail -join '  |  ')) -ForegroundColor Gray }
            if ($x -and $x.Loc) {
                # rev-4 reports always explain themselves, including the
                # honest "not mappable - <why>" case
                Write-Host ('      ' + $x.Loc) -ForegroundColor Cyan
                if ($x.Bar) { Write-Host ('      hub [' + $x.Bar + '] edge') -ForegroundColor Cyan }
            } elseif (-not ($x -and $x.Rev -ge 3)) {
                Write-Host '      (report predates the current analysis - run FINISH.bat once to refresh it)' -ForegroundColor DarkGray
            }
        }
    }
    if ($secFailed.Count -gt 0) {
        Write-Host ''
        Write-Host '  --- FAILED - the split could not produce an image: run FINISH.bat -----' -ForegroundColor Red
        foreach ($r in $secFailed) { & $rowLine $r 'Red' }
    }
    if ($secIncomplete.Count -gt 0) {
        Write-Host ''
        Write-Host '  --- INCOMPLETE - interrupted rips: re-insert, choose [C] Continue -----' -ForegroundColor Red
        foreach ($r in $secIncomplete) { & $rowLine $r 'Red' }
    }
    if ($secSuspect.Count -gt 0) {
        Write-Host ''
        Write-Host '  --- SUSPECT - read cleanly but failing checksums: clean and re-rip ----' -ForegroundColor Red
        foreach ($r in $secSuspect) { & $rowLine $r 'Red' }
    }
    if ($secDone.Count -gt 0) {
        Write-Host ''
        Write-Host '  --- COMPLETE - done, with by-design or boundary notes ------------------' -ForegroundColor Cyan
        foreach ($r in $secDone) { & $rowLine $r 'Cyan' }
    }
    if ($secPerfect.Count -gt 0) {
        Write-Host ''
        Write-Host '  --- PERFECT - fully verified -------------------------------------------' -ForegroundColor Green
        foreach ($r in $secPerfect) { & $rowLine $r 'Green' }
    }
    if ($secOther.Count -gt 0) {
        Write-Host ''
        Write-Host '  --- IN PROGRESS / NO REPORT YET ----------------------------------------' -ForegroundColor DarkGray
        foreach ($r in $secOther) {
            $c = 'Gray'
            if ($r.Status -eq '(ripping right now)') { $c = 'White' }
            & $rowLine $r $c
        }
    }
    $dups = @($shaMap.GetEnumerator() | Where-Object { $_.Value.Count -gt 1 })
    if ($dups.Count -gt 0) {
        Write-Host ''
        Write-Host '  --- BYTE-IDENTICAL DUMPS - the same disc ripped under two names? ------' -ForegroundColor Magenta
        foreach ($g in $dups) {
            Write-Host ('      ' + ($g.Value -join '   ==   ')) -ForegroundColor Magenta
        }
        Write-Host '      (identical image hashes - one of each pair is redundant)' -ForegroundColor DarkGray
    }
    Write-Host ''
    # Write to a temp file and swap, so a crash mid-write can never leave the
    # archive's only index half-written. PID in the name so two concurrent
    # RIP windows cannot fight over one temp file. The swap itself is guarded:
    # the CSV being open in Excel must not kill the whole session.
    $tmp = $csv + ".$PID.tmp"
    Write-Host ''
    try {
        $rows | Export-Csv -LiteralPath $tmp -NoTypeInformation -Encoding UTF8
        Move-Item -LiteralPath $tmp -Destination $csv -Force
        Write-Ok ("index written to " + $csv)
    } catch {
        Write-Warn2 ('could not write the index file (is it open in another program?): ' + $_.Exception.Message)
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
    Write-Host ("  total: {0} discs, {1} GB" -f $rows.Count, [math]::Round((($rows | Measure-Object SizeGB -Sum).Sum), 2)) -ForegroundColor Cyan
    if (-not $Quiet) { Pause-Here }
}

# ===================================================================== main ==
try {
    $host.UI.RawUI.WindowTitle = 'Disc Archive'
    Clear-Host

    # One stray click in QuickEdit mode freezes all console output until a key
    # is pressed - fatal to an unattended overnight rip. Turn it off for this
    # session; the original mode is restored on the way out.
    if ($Tune.DisableQuickEdit -and (Initialize-RdRunner)) {
        try { $script:ConsoleMode0 = [ConsoleUtil]::DisableQuickEdit() } catch { }
    }
    Write-Host ''
    Write-Host '   ____  _            _             _     _           ' -ForegroundColor DarkCyan
    Write-Host '  |  _ \(_)___  ___  / \   _ __ ___| |__ (_)_   _____ ' -ForegroundColor DarkCyan
    Write-Host '  | | | | / __|/ __|/ _ \ | ,__/ __| ,_ \| \ \ / / _ \' -ForegroundColor DarkCyan
    Write-Host '  | |_| | \__ \ (__/ ___ \| | | (__| | | | |\ V /  __/' -ForegroundColor DarkCyan
    Write-Host '  |____/|_|___/\___/_/   \_\_|  \___|_| |_|_| \_/ \___|' -ForegroundColor DarkCyan
    Write-Host ''

    $script:Rd = Find-Redumper
    if (-not $script:Rd) {
        Write-Err2 'redumper.exe not found.'
        Write-Info 'Put this script in the same folder as redumper.exe.'
        Pause-Here; exit 1
    }
    # 2>&1 on a native command while ErrorActionPreference is 'Stop' turns any
    # stderr chatter into a terminating error on PowerShell 5.1 - relax it for
    # this one call so a redumper build that warns on stderr cannot kill every
    # launch of every mode at startup.
    $oldEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $ver = ''
    try { $ver = ((& $script:Rd --version 2>&1) -join ' ').Trim() } catch { }
    $ErrorActionPreference = $oldEap
    if (-not $ver) { $ver = 'redumper (version unknown)' }
    $script:Build = $ver
    Write-Info ("redumper : " + $script:Rd)
    Write-Info ("version  : " + $ver)

    $script:Cfg = Load-Config
    $root = $OutRoot
    if (-not $root) { $root = $script:Cfg.OutRoot }
    if (-not $root) { $root = Get-BestOutRoot }
    $root = $root.TrimEnd('\')

    if (-not (Test-Path -LiteralPath $root)) {
        Write-Host ''
        Write-Info ("Archive folder does not exist yet: $root")
        Write-Info ("(chosen automatically: " + (Get-FreeGB $root) + ' GB free there)')
        $c = Read-Choice -Prompt 'Create it and use it? [Y/N]:' -Keys 'YN' -Default 'Y'
        if ($c -ne 'Y') {
            $typed = Read-Host '  Full path to use instead'
            # Trim quotes from BOTH ends - Explorer's "Copy as path" wraps the
            # whole path in quotes, and a leading one crashes New-Item.
            if ($typed) { $root = $typed.Trim().Trim('"').TrimEnd('\') }
        }
        New-Item -ItemType Directory -Path $root -Force | Out-Null
    }
    $script:Cfg.OutRoot = $root
    Save-Config $script:Cfg

    Write-Info ("archive  : " + $root + '   (' + (Get-FreeGB $root) + ' GB free)')

    switch ($Mode) {
        'Finish'   { Invoke-FinishMode -OutRoot $root }
        'Reverify' { Invoke-ReverifyMode -OutRoot $root }
        'Iso'      { Invoke-IsoMode -OutRoot $root }
        'Analyze'  { Invoke-AnalyzeMode -OutRoot $root }
        'Rescue' { Invoke-RescueMode -OutRoot $root }
        'Verify' { Invoke-VerifyMode -OutRoot $root }
        'Index'  { Invoke-IndexMode  -OutRoot $root }
        default  {
            $drv = Resolve-OpticalDrive -Preferred $Drive
            if (-not $drv) {
                Write-Err2 'No optical drive found on this system.'
                Write-Info 'If it is a USB drive, unplug and replug it, then try again.'
                Pause-Here; exit 1
            }
            $script:Cfg.LastDrive = $drv.Letter
            Save-Config $script:Cfg
            Write-Info ("drive    : " + $drv.Letter + '  ' + $drv.Caption)
            Set-DriveArgs $drv

            $n = Invoke-ArchiveLoop -OutRoot $root -DriveObj $drv
            if ($n -gt 0 -and $Tune.RebuildIndexAtEnd) {
                Invoke-IndexMode -OutRoot $root -Quiet
            }
            Write-Host ''
            Write-Rule
            Write-Host ("   Session finished - $n disc(s) archived into $root") -ForegroundColor Cyan
            Write-Host '   Go back a shelf and grab the next stack.' -ForegroundColor DarkGray
            Write-Rule
            Pause-Here
        }
    }
    exit 0
}
catch {
    Write-Host ''
    Write-Err2 ($_.Exception.Message)
    Write-Host ($_.ScriptStackTrace) -ForegroundColor DarkGray
    Pause-Here
    exit 1
}
finally {
    if ($script:ConsoleMode0) {
        try { [ConsoleUtil]::RestoreMode([uint32]$script:ConsoleMode0) } catch { }
    }
}
