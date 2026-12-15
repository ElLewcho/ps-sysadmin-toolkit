<#
.SYNOPSIS
    Silent in-place repair (keep apps, files and settings) for devices whose
    cumulative updates fail with 0x80240035 / 0x800f081f.

.DESCRIPTION
    Designed to run as SYSTEM from an RMM tool (NinjaOne, Intune, PDQ, etc.)
    across many devices:
      1. Skips devices that are already patched or don't show the failure.
      2. Checks disk space, power and pending restarts.
      3. Picks the ISO matching the device's original install language.
      4. Copies the ISO locally (UNC share or HTTPS URL), with progress output.
      5. Checks the ISO's build, edition and language match the device.
      6. Mounts it and runs setup.exe /auto upgrade /quiet, with progress output.
      7. Deletes the ISO on success. Never restarts unless -Reboot is given.

    Run with -CheckOnly first to see which devices qualify without changing anything.

    Provide the ISO with EITHER -IsoSource (one ISO for all devices) OR
    -IsoByLanguage (one ISO per base language).

.PARAMETER IsoSource
    One ISO for every device: a UNC path or HTTPS URL. Devices whose base
    language doesn't match the ISO are skipped (exit 24).

.PARAMETER IsoByLanguage
    One ISO per base language. Either a hashtable:
        -IsoByLanguage @{ 'en-US' = 'https://.../en-us.iso'; 'en-GB' = '\\srv\share\en-gb.iso' }
    or, for RMM tools that only pass strings, "lang=source" pairs separated by "|":
        -IsoByLanguage "en-US=https://.../en-us.iso|en-GB=\\srv\share\en-gb.iso"
    Devices with a base language that isn't listed are skipped (exit 26).

.PARAMETER MinUBR
    Devices whose update build revision (the number after the dot in e.g.
    26100.4351) is at or above this value are treated as already patched and
    skipped. Set it to the UBR of the update that was failing. 0 = don't skip.

.PARAMETER CheckOnly
    Report eligibility only. Downloads nothing, installs nothing.

.PARAMETER Force
    Run even if the device doesn't show the 0x800f081f staging failure.

.PARAMETER Reboot
    Let setup restart the device automatically when it's ready.

.NOTES
    Allow an RMM script timeout of at least 2.5 hours (download + setup's first phase).
    Requires Windows PowerShell 5.1 and the built-in Storage/DISM modules.
    Exit codes:
      0   Setup staged successfully; restart to finish (or already restarting with -Reboot)
      10  Skipped: already patched
      11  Skipped: no 0x800f081f failure found (use -Force to override)
      12  CheckOnly: device qualifies, nothing done
      20  Not running as administrator/SYSTEM
      21  Not enough free disk space
      22  On battery
      23  ISO copy/download failed
      24  ISO doesn't match this device (build, edition or language)
      25  Setup reported an error (see log and SetupLogs folder)
      26  No ISO configured for this device's base language
    Log: C:\ProgramData\ComponentStoreRepair\InPlaceRepair-<timestamp>.log
#>
[CmdletBinding()]
param(
    [string]$IsoSource,
    [object]$IsoByLanguage,
    [int]$MinUBR = 0,
    [switch]$CheckOnly,
    [switch]$Force,
    [switch]$Reboot
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'   # Speeds up downloads in PS 5.1

$workDir = Join-Path $env:ProgramData 'ComponentStoreRepair'
$null    = New-Item -ItemType Directory -Path $workDir -Force
$logFile = Join-Path $workDir ("InPlaceRepair-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))
$isoPath = Join-Path $workDir 'Win11-Repair.iso'
$setupLogDir = Join-Path $workDir 'SetupLogs'

function Write-Log {
    param([string]$Message)
    $line = "{0:yyyy-MM-dd HH:mm:ss}  {1}" -f (Get-Date), $Message
    Write-Host $line
    Add-Content -Path $logFile -Value $line
}

function Format-Elapsed {
    param([TimeSpan]$Span)
    '{0:00}:{1:00}:{2:00}' -f [math]::Floor($Span.TotalHours), $Span.Minutes, $Span.Seconds
}

# Download/copy with a progress line every $ReportSeconds. Uses BITS (works for
# HTTPS and UNC paths); falls back to a streamed HTTP download or Copy-Item.
function Get-IsoWithProgress {
    param([string]$Source, [string]$Destination, [int]$ReportSeconds = 15)

    $sw = [Diagnostics.Stopwatch]::StartNew()
    $job = $null
    try {
        $job = Start-BitsTransfer -Source $Source -Destination $Destination -Priority Foreground -Asynchronous -DisplayName 'InPlaceRepair ISO'
        Write-Log 'Download started (BITS).'
        $lastBytes = 0; $lastTime = 0
        while ($job.JobState -in 'Queued', 'Connecting', 'Transferring', 'TransientError', 'Suspended') {
            Start-Sleep -Seconds $ReportSeconds
            $done  = $job.BytesTransferred
            $total = $job.BytesTotal
            $secs  = $sw.Elapsed.TotalSeconds
            $mbps  = if ($secs -gt $lastTime) { [math]::Round((($done - $lastBytes) * 8 / 1MB) / ($secs - $lastTime), 1) } else { 0 }
            $lastBytes = $done; $lastTime = $secs
            if ($total -gt 0 -and $total -ne [uint64]::MaxValue) {
                $pct = [math]::Round($done / $total * 100, 1)
                $eta = if ($mbps -gt 0) { ' - about {0} min left' -f [math]::Ceiling((($total - $done) * 8 / 1MB) / $mbps / 60) } else { '' }
                Write-Log ("Downloading: {0}% ({1:N0} of {2:N0} MB) at {3} Mbit/s{4} [{5}]" -f $pct, ($done / 1MB), ($total / 1MB), $mbps, $eta, (Format-Elapsed $sw.Elapsed))
            } else {
                Write-Log ("Downloading: {0:N0} MB so far, state {1} [{2}]" -f ($done / 1MB), $job.JobState, (Format-Elapsed $sw.Elapsed))
            }
            if ($job.JobState -eq 'TransientError') { Write-Log "  BITS reports a temporary error, retrying: $($job.ErrorDescription)" }
        }
        if ($job.JobState -ne 'Transferred') {
            $msg = "BITS job ended in state $($job.JobState): $($job.ErrorDescription)"
            Remove-BitsTransfer -BitsJob $job -ErrorAction SilentlyContinue
            throw $msg
        }
        Complete-BitsTransfer -BitsJob $job
        Write-Log ("Download finished in {0}." -f (Format-Elapsed $sw.Elapsed))
        return
    } catch {
        if ($job) { Remove-BitsTransfer -BitsJob $job -ErrorAction SilentlyContinue }
        Write-Log "BITS didn't work ($($_.Exception.Message)). Trying a direct copy instead."
        if (Test-Path $Destination) { Remove-Item $Destination -Force -ErrorAction SilentlyContinue }
    }

    if ($Source -notmatch '^https?://') {
        Write-Log 'Copying from the share (no progress available for this method; this can take a while) ...'
        Copy-Item -Path $Source -Destination $Destination -Force
        Write-Log ("Copy finished in {0}." -f (Format-Elapsed $sw.Elapsed))
        return
    }

    $req = [Net.HttpWebRequest]::Create($Source)
    $req.Timeout = 60000
    $resp = $req.GetResponse()
    $total = $resp.ContentLength
    $in  = $resp.GetResponseStream()
    $out = [IO.File]::Create($Destination)
    try {
        $buffer = New-Object byte[] (4MB)
        $done = 0; $nextReport = $ReportSeconds
        while (($read = $in.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $out.Write($buffer, 0, $read)
            $done += $read
            if ($sw.Elapsed.TotalSeconds -ge $nextReport) {
                $nextReport += $ReportSeconds
                $pct = if ($total -gt 0) { '{0}%' -f [math]::Round($done / $total * 100, 1) } else { '?%' }
                Write-Log ("Downloading: {0} ({1:N0} of {2:N0} MB) [{3}]" -f $pct, ($done / 1MB), ($total / 1MB), (Format-Elapsed $sw.Elapsed))
            }
        }
    } finally {
        $out.Dispose(); $in.Dispose(); $resp.Dispose()
    }
    Write-Log ("Download finished in {0}." -f (Format-Elapsed $sw.Elapsed))
}

# Reads the last meaningful line of a log that another process has open.
function Get-LogTail {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
        try {
            $len = [math]::Min($fs.Length, 16KB)
            $null = $fs.Seek(-$len, 'End')
            $buf = New-Object byte[] $len
            $null = $fs.Read($buf, 0, $len)
        } finally { $fs.Dispose() }
        $text = [Text.Encoding]::UTF8.GetString($buf)
        $line = ($text -split "`r?`n") | Where-Object { $_ -match '\S' } | Select-Object -Last 1
        # setupact.log lines start with "date time, Level  Component  message"
        $line = ($line -replace '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2},\s*', '') -replace '\s+', ' '
        if ($line.Length -gt 160) { $line = $line.Substring(0, 160) + '...' }
        return $line
    } catch { return $null }
}

function Exit-With {
    param([int]$Code, [string]$Message)
    Write-Log $Message
    Write-Log "Exit code $Code"
    exit $Code
}

# --- Preflight --------------------------------------------------------------
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Host 'Must run as administrator or SYSTEM.'; exit 20 }

$cv      = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$build   = [int]$cv.CurrentBuild
$ubr     = [int]$cv.UBR
$edition = $cv.EditionID
$lang    = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\Language').InstallLanguage
$langTag = ([Globalization.CultureInfo]::GetCultureInfo([Convert]::ToInt32($lang, 16))).Name
Write-Log ("Device {0}: build {1}.{2} ({3}), edition {4}, base language {5}" -f $env:COMPUTERNAME, $build, $ubr, $cv.DisplayVersion, $edition, $langTag)

if ($MinUBR -gt 0 -and $ubr -ge $MinUBR) { Exit-With 10 "Already on $build.$ubr (>= $MinUBR). Nothing to do." }

# Pick the ISO that matches the language Windows was originally installed in.
# "Keep apps and files" only works when the ISO language matches.
if (-not $IsoSource) {
    if (-not $IsoByLanguage) { Exit-With 26 'No ISO given. Pass -IsoSource or -IsoByLanguage.' }

    $map = @{}
    if ($IsoByLanguage -is [hashtable]) {
        foreach ($k in $IsoByLanguage.Keys) { $map[$k.ToString().Trim()] = [string]$IsoByLanguage[$k] }
    } else {
        foreach ($pair in ([string]$IsoByLanguage -split '\|')) {
            if ($pair -match '^\s*([A-Za-z]{2,3}(-[A-Za-z0-9]+)*)\s*=(.+)$') { $map[$Matches[1]] = $Matches[3].Trim() }
            elseif ($pair.Trim()) { Write-Log "WARNING: ignoring malformed -IsoByLanguage entry: $pair" }
        }
    }
    $key = $map.Keys | Where-Object { $_ -eq $langTag } | Select-Object -First 1   # case-insensitive
    if (-not $key -or -not $map[$key]) {
        Exit-With 26 ("No ISO configured for base language {0} (InstallLanguage {1}). Configured: {2}" -f $langTag, $lang, (($map.Keys | Sort-Object) -join ', '))
    }
    $IsoSource = $map[$key]
    Write-Log "Using the $langTag ISO."
}
$isoName = ($IsoSource -split '[?#]')[0] -split '[/\\]' | Select-Object -Last 1
Write-Log "ISO source: $isoName"

# Microsoft download links carry their expiry in P1 (Unix time). Catch expired ones early.
if ($IsoSource -match '[?&]P1=(\d+)') {
    $expires = [DateTimeOffset]::FromUnixTimeSeconds([long]$Matches[1]).UtcDateTime
    Write-Log ("Download link expires {0:yyyy-MM-dd HH:mm} UTC" -f $expires)
    if ($expires -lt (Get-Date).ToUniversalTime().AddMinutes(30)) {
        Exit-With 23 'The download link has expired (or expires within 30 minutes). Get a fresh link and pass it as a parameter.'
    }
}

# Look for the tell-tale staging failure in the Setup event log (last 30 days).
$stagingFailures = Get-WinEvent -FilterHashtable @{ LogName = 'Setup'; Id = 3; StartTime = (Get-Date).AddDays(-30) } -ErrorAction SilentlyContinue |
    Where-Object { $_.Message -match 'Staged state\. Status: 0x800f081f' }
$failCount = ($stagingFailures | Measure-Object).Count
Write-Log "0x800f081f staging failures in the last 30 days: $failCount"
if ($failCount -eq 0 -and -not $Force) {
    Exit-With 11 'No 0x800f081f staging failures found; this device may have a different problem. Use -Force to run anyway.'
}

$freeGB = [math]::Round((Get-PSDrive -Name ($env:SystemDrive.TrimEnd(':'))).Free / 1GB, 1)
Write-Log "Free space on ${env:SystemDrive}: $freeGB GB"
if ($freeGB -lt 30) { Exit-With 21 'Less than 30 GB free (ISO + setup need about 30 GB).' }

$battery = Get-CimInstance -ClassName Win32_Battery -ErrorAction SilentlyContinue
if ($battery -and ($battery | Where-Object { $_.BatteryStatus -eq 1 })) {
    Exit-With 22 'Device is on battery. Plug it in and run again.'
}

$pending = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
           (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
if ($pending) { Write-Log 'WARNING: a restart is pending. Setup may refuse to start until the device restarts.' }

if ($CheckOnly) { Exit-With 12 'Device qualifies for the in-place repair. -CheckOnly set, so stopping here.' }

# --- Get the ISO ---------------------------------------------------------------
$isoMarker = "$isoPath.source"
try {
    # Reuse a complete ISO from an earlier run (e.g. if setup failed and you're re-running).
    $reuse = (Test-Path $isoPath) -and (Test-Path $isoMarker) -and
             ((Get-Content $isoMarker -Raw).Trim() -eq $isoName) -and
             ((Get-Item $isoPath).Length -gt 3GB)
    if ($reuse) {
        Write-Log "Reusing $isoName already downloaded by an earlier run."
    } else {
        if (Test-Path $isoPath)   { Remove-Item $isoPath -Force }
        if (Test-Path $isoMarker) { Remove-Item $isoMarker -Force }
        Write-Log "Getting $isoName (about 8-9 GB). Progress is shown every 15 seconds."
        Get-IsoWithProgress -Source $IsoSource -Destination $isoPath
        Set-Content -Path $isoMarker -Value $isoName
    }
    $sizeGB = [math]::Round((Get-Item $isoPath).Length / 1GB, 2)
    Write-Log "ISO copied: $sizeGB GB"
    if ($sizeGB -lt 3) { throw "ISO is only $sizeGB GB; the copy is probably incomplete." }
} catch {
    Exit-With 23 "Couldn't get the ISO: $($_.Exception.Message)"
}

# --- Mount and check the ISO matches the device -------------------------------
$mounted = $false
try {
    Write-Log 'Mounting the ISO ...'
    $img = Mount-DiskImage -ImagePath $isoPath -PassThru
    $mounted = $true
    $drive = (($img | Get-Volume).DriveLetter | Select-Object -First 1) + ':'
    Write-Log "ISO mounted as $drive. Checking its edition, build and language ..."

    $imageFile = @("$drive\sources\install.wim", "$drive\sources\install.esd") | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $imageFile) { throw 'No install.wim or install.esd on the ISO.' }

    $match = $null
    foreach ($i in Get-WindowsImage -ImagePath $imageFile) {
        $info = Get-WindowsImage -ImagePath $imageFile -Index $i.ImageIndex
        if ($info.EditionId -eq $edition) { $match = $info; break }
    }
    if (-not $match) { throw "ISO has no $edition edition." }

    $isoBuild = [int]$match.Version.Split('.')[2]
    $isoLangs = $match.Languages -join ','
    Write-Log ("ISO image: {0}, version {1}, languages {2}" -f $match.ImageName, $match.Version, $isoLangs)

    if ($isoBuild -lt $build)            { throw "ISO build $isoBuild is older than the device ($build)." }
    if ($match.Languages -notcontains $langTag) { throw "ISO language ($isoLangs) doesn't match the device ($langTag); apps and files can't be kept." }
    Write-Log 'ISO matches this device.'
} catch {
    if ($mounted) { Dismount-DiskImage -ImagePath $isoPath | Out-Null }
    Exit-With 24 "ISO check failed: $($_.Exception.Message)"
}

# --- Run setup --------------------------------------------------------------
$setupArgs = @(
    '/auto', 'upgrade', '/quiet', '/eula', 'accept',
    '/dynamicupdate', 'enable', '/compat', 'ignorewarning',
    '/showoobe', 'none', '/copylogs', "`"$setupLogDir`""
)
if (-not $Reboot) { $setupArgs += '/noreboot' }

Write-Log "Running setup.exe $($setupArgs -join ' ')"
Write-Log 'This usually takes 30-90 minutes before the restart. Progress is shown every 30 seconds.'

$setupLog      = 'C:\$WINDOWS.~BT\Sources\Panther\setupact.log'
$progressKey   = 'HKLM:\SYSTEM\Setup\MoSetup\Volatile'
$sw            = [Diagnostics.Stopwatch]::StartNew()
$p             = Start-Process -FilePath "$drive\setup.exe" -ArgumentList $setupArgs -PassThru
$null          = $p.Handle   # Cache the handle so ExitCode is available after it exits.
$lastPct = $null; $lastLine = $null

while (-not $p.WaitForExit(30000)) {
    $pct = (Get-ItemProperty -Path $progressKey -Name SetupProgress -ErrorAction SilentlyContinue).SetupProgress
    $workers = @(Get-Process -Name SetupHost, SetupPrep -ErrorAction SilentlyContinue).Count
    $line = Get-LogTail -Path $setupLog

    $status = if ($null -ne $pct) { "$pct% complete" } else { 'starting up' }
    Write-Log ("Setup running: {0}, {1} setup process(es) active [{2}]" -f $status, $workers, (Format-Elapsed $sw.Elapsed))
    if ($line -and $line -ne $lastLine) { Write-Log "  setupact.log: $line" }
    if ($pct -ne $lastPct) { $pctSince = $sw.Elapsed }
    elseif ($pctSince -and ($sw.Elapsed - $pctSince).TotalMinutes -ge 10 -and [int]($sw.Elapsed - $pctSince).TotalSeconds % 600 -lt 30) {
        Write-Log ("  Still at {0}% after {1:N0} minutes. That's normal in some phases; setupact.log shows whether it's still working." -f $pct, ($sw.Elapsed - $pctSince).TotalMinutes)
    }
    $lastPct = $pct; $lastLine = $line
}

$code = $p.ExitCode
Write-Log ("setup.exe finished after {0}." -f (Format-Elapsed $sw.Elapsed))
$hex  = '0x{0:X8}' -f $code
Write-Log "setup.exe exit code $code ($hex)"

Dismount-DiskImage -ImagePath $isoPath | Out-Null

# setup.exe returns 0 on success, or 0x3 (3) when it's staged and waiting for a restart.
if ($code -in 0, 3) {
    # Setup has copied everything it needs to C:\$WINDOWS.~BT, so the ISO can go.
    try {
        if ((Get-DiskImage -ImagePath $isoPath -ErrorAction SilentlyContinue).Attached) {
            Dismount-DiskImage -ImagePath $isoPath | Out-Null
        }
        $isoGB = [math]::Round((Get-Item $isoPath).Length / 1GB, 1)
        Remove-Item -Path $isoPath, $isoMarker -Force -ErrorAction Stop
        Write-Log "Deleted the ISO ($isoGB GB freed)."
    } catch {
        Write-Log "WARNING: couldn't delete the ISO at $isoPath ($($_.Exception.Message)). Delete it manually to free about 8-9 GB."
    }
    if ($Reboot) { Exit-With 0 'Setup staged. The device will restart to finish (30-60 minutes, several restarts).' }
    Exit-With 0 'Setup staged. Restart the device to finish (30-60 minutes, several restarts).'
}

$known = @{
    '0xC1900208' = 'Compatibility block: an app or driver is blocking the upgrade.'
    '0xC1900204' = 'Migration choice not available: ISO edition or language mismatch.'
    '0xC1900107' = 'A previous upgrade is still pending cleanup; restart and try again.'
    '0xC1900200' = 'Device does not meet the minimum requirements.'
    '0xC190020E' = 'Not enough free disk space.'
    '0xC1900101' = 'Driver error during setup (often a storage, network or security driver).'
}
$reason = if ($known.ContainsKey($hex)) { $known[$hex] } else { 'See setupact.log for details.' }
Exit-With 25 ("Setup failed with {0}: {1} Logs: {2} and C:\`$WINDOWS.~BT\Sources\Panther\setupact.log" -f $hex, $reason, $setupLogDir)
