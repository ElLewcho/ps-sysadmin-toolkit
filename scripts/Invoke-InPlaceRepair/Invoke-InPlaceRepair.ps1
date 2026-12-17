<#
.SYNOPSIS
    Silent in-place repair (keep apps, files and settings) for devices whose
    cumulative updates fail with 0x800f081f (missing component store files).

.DESCRIPTION
    Designed to run as SYSTEM from an RMM tool (NinjaOne, Intune, PDQ, etc.)
    across many devices. Modes:

      (default)        Check, download + verify the ISO, run setup silently.
      -CheckOnly       Report whether the device qualifies. Changes nothing.
      -CompatScanOnly  Download + verify the ISO and run setup's compatibility
                       scan only. Leaves the verified ISO cached for the real run.
      -Verify          After the restart: confirm the repair completed and the
                       device is healthy (including the boot menu and BitLocker).
      -RepairBootMenu  Remove Windows Setup entries left in the boot menu by a
                       failed or interrupted attempt (they can cause a WinRE
                       "Windows Rollback" loop). Backs up the boot configuration first.

    How setup is run:
      - From a copy of the ISO's contents in a folder, not from the mounted ISO.
        With a "DVD" attached, BitLocker can refuse to reseal to the TPM
        (0x80310030, bootable media detected), which left a test device stuck
        in a WinRE "Windows Rollback" loop.
      - BitLocker is suspended for 3 restarts first, and resumed if setup fails.
      - Windows Update is paused (-PauseUpdatesDays, default 2) so it can't start
        its own setup run on top of the staged repair. On a test device Windows
        Update did exactly that hours after staging, replacing the repair; the
        user's restart then interrupted it and it rolled back. -Verify (or a
        failed run) puts the previous pause settings back.
      - With -Reboot, the script restarts the device itself after a warning
        (forced, so open apps can't block it), instead of relying on users.

    Safety checks before setup runs:
      - Only one run at a time (system-wide lock; also exits if setup is running
        or a repair is already staged and waiting for a restart).
      - Refuses to run while the boot menu has leftover Windows Setup entries.
      - Skips devices already patched (-MinVersion) or without 0x800f081f
        staging failures (override with -Force).
      - Skips devices with a pending restart (override with -IgnorePendingRestart).
      - Requires an HTTPS URL or UNC path; plain HTTP is refused.
      - Requires the ISO's SHA-256 hash (-IsoSha256) unless -SkipHashCheck.
      - Requires setup.exe on the ISO to carry a valid Microsoft signature.
      - Requires the ISO to match the device: same build (unless
        -AllowFeatureUpgrade), edition, architecture and base language.
      - Hard timeouts for the download and for setup.

.PARAMETER IsoSource
    One ISO for every device: an HTTPS URL or a UNC path.

.PARAMETER IsoByLanguage
    One ISO per base language. A hashtable:
        @{ 'en-US' = 'https://.../en-us.iso'; 'en-GB' = '\\srv\share\en-gb.iso' }
    or, for RMM tools that only pass strings, "lang=source" pairs separated by "|":
        "en-US=https://.../en-us.iso|en-GB=\\srv\share\en-gb.iso"

.PARAMETER IsoSha256
    Expected SHA-256 of the ISO. Either one hash (used for any ISO) or, with
    -IsoByLanguage, one per language in the same formats as -IsoByLanguage:
        "en-US=<hash>|en-GB=<hash>"
    Microsoft lists the hashes on the Windows 11 download page ("Verify your download").

.PARAMETER SkipHashCheck
    Don't require -IsoSha256. Not recommended: the script runs setup.exe from
    the ISO as SYSTEM. The setup.exe signature check still runs.

.PARAMETER MinVersion
    The build and revision the device should reach, e.g. 26100.4351 (the
    version of the update that was failing). Devices already at or above it
    are skipped; -Verify checks the device reached it. Optional.

.PARAMETER AllowFeatureUpgrade
    Allow an ISO with a newer build than the device (e.g. 26200 media on a
    26100 device). That's a feature upgrade, not a repair, so it's off by default.

.PARAMETER IgnorePendingRestart
    Run even if a restart is pending. Setup may still refuse to start.

.PARAMETER DownloadTimeoutMinutes
    Abort the download after this many minutes. Default 120.

.PARAMETER SetupTimeoutMinutes
    Stop setup after this many minutes. Default 240 (setup alone took
    almost 3 hours on some test devices). Stopping setup before the restart
    is safe: nothing has been applied to the running Windows yet.

.PARAMETER CheckOnly
    Report eligibility only. Downloads nothing, installs nothing.

.PARAMETER CompatScanOnly
    Download and verify the ISO, then run setup's compatibility scan only.

.PARAMETER Verify
    Run after the restart to confirm the repair worked.

.PARAMETER Force
    Run even if the device doesn't show the 0x800f081f staging failure.

.PARAMETER RepairBootMenu
    Remove leftover Windows Setup boot entries and make the running Windows the
    default again. Refuses while setup is running or a repair is staged and
    waiting for its restart.

.PARAMETER Reboot
    Restart the device once setup is staged, after -RebootDelayMinutes. The
    restart is forced so open apps can't cancel it. Recommended: without it,
    BitLocker stays suspended until the user restarts, and a user who picks
    "Shut down" instead of "Restart" can interrupt the repair.

.PARAMETER PauseUpdatesDays
    Pause Windows Update for this many days while setup runs and until the
    restart (the same as Settings > Windows Update > Pause). Default 2; 0 turns
    it off. -Verify lifts the pause once the repair is done. Policies that manage
    Windows Update (WSUS, Windows Update for Business, RMM patching) may override
    it: exclude the device from RMM patching during the repair too.

.PARAMETER NoAutoVerify
    Don't register the post-restart check. By default, once setup has staged,
    the script copies itself to C:\ProgramData\ComponentStoreRepair and
    registers a SYSTEM scheduled task ("InPlaceRepair-Verify") that runs
    -Verify -FixBootMenu 10 minutes after Windows next starts, then deletes
    itself. If the repair rolled back, the same task cleans up the boot menu.

.PARAMETER FixBootMenu
    With -Verify: if Windows Setup entries are left in the boot menu (and no
    repair is waiting for its restart), remove them, as -RepairBootMenu does.

.PARAMETER CustomField
    Name of a NinjaOne text custom field to write each result to, e.g.
    inPlaceRepairStatus, via ninjarmm-cli. Give the field "Automation: Write"
    access in NinjaOne. Works from the scheduled task too, so the post-restart
    result shows up in NinjaOne without anyone running anything.

.PARAMETER RebootDelayMinutes
    With -Reboot, how long to warn the signed-in user before restarting.
    Default 10. 0 restarts straight away.

.NOTES
    Allow an RMM script timeout of at least 5 hours (download + copy + up to
    -SetupTimeoutMinutes for setup). Windows PowerShell 5.1. Relaunches itself
    in 64-bit PowerShell if started from a 32-bit RMM agent.

    Exit codes:
      0   Setup staged; restart to finish (scheduled automatically with -Reboot)
      10  Skipped: already at or above -MinVersion
      11  Skipped: no 0x800f081f staging failures found (use -Force)
      12  -CheckOnly: device qualifies, nothing done
      13  -CompatScanOnly: no compatibility problems found
      14  -Verify: repair completed and device is healthy
      15  -RepairBootMenu: boot menu cleaned up (or was already clean)
      20  Not running as administrator/SYSTEM
      21  Not enough free disk space
      22  On battery
      23  ISO download failed, timed out, or link expired
      24  Copying the ISO's contents failed, or the ISO doesn't match this device
          (build, edition, architecture or language)
      25  Setup reported an error (see log and SetupLogs folder)
      26  No ISO configured for this device's base language
      27  ISO integrity failure: hash missing/mismatched, or setup.exe signature invalid
      28  Another repair is already running, or one is staged and waiting for a restart
      29  A restart is pending; restart and run again (or -IgnorePendingRestart)
      30  Setup timed out and was stopped
      31  -Verify: repair not completed or device not healthy (see log)
      32  Invalid parameters
      33  Leftover Windows Setup entries in the boot menu; run -RepairBootMenu first
      34  BitLocker couldn't be suspended
      35  -RepairBootMenu failed or refused (see log)
    Log: C:\ProgramData\ComponentStoreRepair\InPlaceRepair-<timestamp>.log
#>
[CmdletBinding()]
param(
    [string]$IsoSource,
    [object]$IsoByLanguage,
    [object]$IsoSha256,
    [switch]$SkipHashCheck,
    [string]$MinVersion,
    [switch]$AllowFeatureUpgrade,
    [switch]$IgnorePendingRestart,
    [ValidateRange(5, 1440)] [int]$DownloadTimeoutMinutes = 120,
    [ValidateRange(30, 1440)] [int]$SetupTimeoutMinutes = 240,
    [switch]$CheckOnly,
    [switch]$CompatScanOnly,
    [switch]$Verify,
    [switch]$RepairBootMenu,
    [switch]$Force,
    [switch]$Reboot,
    [ValidateRange(0, 1440)] [int]$RebootDelayMinutes = 10,
    [ValidateRange(0, 7)] [int]$PauseUpdatesDays = 2,
    [switch]$NoAutoVerify,
    [switch]$FixBootMenu,
    [string]$CustomField
)

# --- Relaunch in 64-bit PowerShell if a 32-bit RMM agent started us -----------
# (32-bit PowerShell sees redirected registry keys and can't use the DISM module properly.)
if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
    $ps64 = Join-Path $env:WINDIR 'SysNative\WindowsPowerShell\v1.0\powershell.exe'
    if ($PSCommandPath -and (Test-Path $ps64)) {
        $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
        foreach ($kv in $PSBoundParameters.GetEnumerator()) {
            $v = $kv.Value
            if ($v -is [System.Management.Automation.SwitchParameter]) {
                if ($v.IsPresent) { $argList += "-$($kv.Key)" }
            } elseif ($v -is [hashtable]) {
                $flat = ($v.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join '|'
                $argList += "-$($kv.Key)", "`"$flat`""
            } else {
                $argList += "-$($kv.Key)", "`"$v`""
            }
        }
        $p = Start-Process -FilePath $ps64 -ArgumentList $argList -NoNewWindow -Wait -PassThru
        exit $p.ExitCode
    }
    Write-Host 'WARNING: running in 32-bit PowerShell and could not relaunch in 64-bit. Results may be unreliable.'
}

# --- NinjaOne ---------------------------------------------------------------------------
# NinjaOne script variables (environment variables; names aren't case-sensitive):
#   IsoSource (String/Text)              link or UNC path to the ISO
#   Repair Boot Menu (Checkbox)          only remove leftover setup boot entries (WinRE loop fix)
#   Ignore Pending Restart (Checkbox)    run even if the device is waiting to restart
#   Force (Checkbox)                     repair even without 0x800f081f failures
#   Reboot (Checkbox)                    restart 10 minutes after staging (on if the box is missing)
# From NinjaOne the hash check is skipped (setup.exe's signature is still checked).
# A wrong ISO (language, edition, build) stops with exit 24 and says why.
# Typed parameters always win. #NINJA-VARS-START
function Test-NinjaBox([string]$Name) { "$([Environment]::GetEnvironmentVariable($Name))".Trim() -match '^(true|1|yes)$' }
if (-not $IsoSource -and -not $IsoByLanguage -and "$env:isoSource".Trim()) {
    $IsoSource = "$env:isoSource".Trim()
    if (-not $IsoSha256) { $SkipHashCheck = [switch]$true }
    if (-not $PSBoundParameters.ContainsKey('Reboot')) {
        $Reboot = [switch](($null -eq $env:reboot) -or (Test-NinjaBox 'reboot'))
    }
}
if (-not $PSBoundParameters.ContainsKey('RepairBootMenu')       -and (Test-NinjaBox 'repairBootMenu'))       { $RepairBootMenu       = [switch]$true }
if (-not $PSBoundParameters.ContainsKey('IgnorePendingRestart') -and (Test-NinjaBox 'ignorePendingRestart')) { $IgnorePendingRestart = [switch]$true }
if (-not $PSBoundParameters.ContainsKey('Force')                -and (Test-NinjaBox 'force'))                { $Force                = [switch]$true }
# #NINJA-VARS-END

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'   # Speeds up downloads in PS 5.1

$workDir     = Join-Path $env:ProgramData 'ComponentStoreRepair'
$null        = New-Item -ItemType Directory -Path $workDir -Force
$logFile     = Join-Path $workDir ("InPlaceRepair-{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))
$isoPath     = Join-Path $workDir 'Win11-Repair.iso'
$isoMarker   = "$isoPath.source"
$stateFile   = Join-Path $workDir 'InPlaceRepair-state.json'
$setupLogDir = Join-Path $workDir 'SetupLogs'
$script:Mutex = $null

# --- Helpers ------------------------------------------------------------------
function Write-Log {
    param([string]$Message)
    $line = "{0:yyyy-MM-dd HH:mm:ss}  {1}" -f (Get-Date), $Message
    Write-Host $line
    Add-Content -Path $logFile -Value $line
}

# Writes a one-line result to a NinjaOne custom field, if -CustomField was given.
function Set-NinjaField {
    param([string]$Value)
    if (-not $CustomField) { return }
    $cli = Join-Path $env:ProgramData 'NinjaRMMAgent\ninjarmm-cli.exe'
    if (-not (Test-Path $cli)) { Write-Log "Note: ninjarmm-cli.exe not found; can't write custom field '$CustomField'."; return }
    if ($Value.Length -gt 900) { $Value = $Value.Substring(0, 900) + '...' }
    try { $null = & $cli set $CustomField $Value 2>&1 } catch { Write-Log "Couldn't write custom field '$CustomField': $($_.Exception.Message)" }
}

function Exit-With {
    param([int]$Code, [string]$Message)
    Write-Log $Message
    Write-Log "Exit code $Code"
    Set-NinjaField ("{0:yyyy-MM-dd HH:mm} exit {1}: {2}" -f (Get-Date), $Code, $Message)
    if ($script:Mutex) { try { $script:Mutex.ReleaseMutex() } catch { } }
    exit $Code
}

function Format-Elapsed {
    param([TimeSpan]$Span)
    '{0:00}:{1:00}:{2:00}' -f [math]::Floor($Span.TotalHours), $Span.Minutes, $Span.Seconds
}

# Turns a hashtable or "key=value|key=value" string into a case-insensitive map.
function ConvertTo-LanguageMap {
    param([object]$Value, [string]$Name)
    $map = @{}
    if ($null -eq $Value) { return $map }
    if ($Value -is [hashtable]) {
        foreach ($k in $Value.Keys) { $map[$k.ToString().Trim()] = ([string]$Value[$k]).Trim() }
    } else {
        foreach ($pair in ([string]$Value -split '\|')) {
            if ($pair -match '^\s*([A-Za-z]{2,3}(-[A-Za-z0-9]+)*)\s*=(.+)$') { $map[$Matches[1]] = $Matches[3].Trim() }
            elseif ($pair.Trim()) { Write-Log "WARNING: ignoring malformed $Name entry: $pair" }
        }
    }
    return $map
}

function Get-MapValue {
    param([hashtable]$Map, [string]$Key)
    $k = $Map.Keys | Where-Object { $_ -eq $Key } | Select-Object -First 1   # -eq is case-insensitive
    if ($k) { return $Map[$k] }
    return $null
}

function Test-RebootPending {
    $paths = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
    )
    foreach ($p in $paths) { if (Test-Path $p) { return $true } }
    $pfr = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations
    return [bool]$pfr
}

# Copies a stream to a file with progress lines and a hard deadline.
function Copy-StreamWithProgress {
    param([IO.Stream]$InStream, [string]$Destination, [long]$Total, [Diagnostics.Stopwatch]$Clock, [TimeSpan]$Deadline, [int]$ReportSeconds = 15)
    $out = [IO.File]::Create($Destination)
    try {
        $buffer = New-Object byte[] (4MB)
        $done = 0L; $nextReport = $Clock.Elapsed.TotalSeconds + $ReportSeconds
        $lastBytes = 0L; $lastTime = $Clock.Elapsed.TotalSeconds
        while (($read = $InStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $out.Write($buffer, 0, $read)
            $done += $read
            if ($Clock.Elapsed -gt $Deadline) { throw "Timed out after $([int]$Deadline.TotalMinutes) minutes." }
            if ($Clock.Elapsed.TotalSeconds -ge $nextReport) {
                $nextReport += $ReportSeconds
                $now  = $Clock.Elapsed.TotalSeconds
                $mbps = [math]::Round((($done - $lastBytes) * 8 / 1MB) / [math]::Max($now - $lastTime, 0.001), 1)
                $lastBytes = $done; $lastTime = $now
                if ($Total -gt 0) {
                    $eta = if ($mbps -gt 0) { ' - about {0} min left' -f [math]::Ceiling((($Total - $done) * 8 / 1MB) / $mbps / 60) } else { '' }
                    Write-Log ("Downloading: {0}% ({1:N0} of {2:N0} MB) at {3} Mbit/s{4} [{5}]" -f [math]::Round($done / $Total * 100, 1), ($done / 1MB), ($Total / 1MB), $mbps, $eta, (Format-Elapsed $Clock.Elapsed))
                } else {
                    Write-Log ("Downloading: {0:N0} MB at {1} Mbit/s [{2}]" -f ($done / 1MB), $mbps, (Format-Elapsed $Clock.Elapsed))
                }
            }
        }
        if ($Total -gt 0 -and $done -ne $Total) { throw "Incomplete: got $done of $Total bytes." }
    } finally {
        $out.Dispose()
    }
}

# Gets the ISO over HTTPS (BITS first, then a direct stream) or from a UNC path,
# with progress and a hard timeout.
function Get-IsoWithProgress {
    param([string]$Source, [string]$Destination, [int]$TimeoutMinutes, [int]$ReportSeconds = 15)

    $clock    = [Diagnostics.Stopwatch]::StartNew()
    $deadline = [TimeSpan]::FromMinutes($TimeoutMinutes)

    if ($Source -match '^https://') {
        $job = $null
        try {
            $job = Start-BitsTransfer -Source $Source -Destination $Destination -Priority Foreground -Asynchronous -DisplayName 'InPlaceRepair ISO'
            Write-Log 'Download started (BITS).'
            $lastBytes = 0; $lastTime = 0
            while ($job.JobState -in 'Queued', 'Connecting', 'Transferring', 'TransientError', 'Suspended') {
                Start-Sleep -Seconds $ReportSeconds
                if ($clock.Elapsed -gt $deadline) { throw "Timed out after $TimeoutMinutes minutes." }
                $done = $job.BytesTransferred; $total = $job.BytesTotal
                $secs = $clock.Elapsed.TotalSeconds
                $mbps = [math]::Round((($done - $lastBytes) * 8 / 1MB) / [math]::Max($secs - $lastTime, 0.001), 1)
                $lastBytes = $done; $lastTime = $secs
                if ($total -gt 0 -and $total -ne [uint64]::MaxValue) {
                    $eta = if ($mbps -gt 0) { ' - about {0} min left' -f [math]::Ceiling((($total - $done) * 8 / 1MB) / $mbps / 60) } else { '' }
                    Write-Log ("Downloading: {0}% ({1:N0} of {2:N0} MB) at {3} Mbit/s{4} [{5}]" -f [math]::Round($done / $total * 100, 1), ($done / 1MB), ($total / 1MB), $mbps, $eta, (Format-Elapsed $clock.Elapsed))
                } else {
                    Write-Log ("Downloading: {0:N0} MB so far, state {1} [{2}]" -f ($done / 1MB), $job.JobState, (Format-Elapsed $clock.Elapsed))
                }
                if ($job.JobState -eq 'TransientError') { Write-Log "  BITS reports a temporary error, retrying: $($job.ErrorDescription)" }
            }
            if ($job.JobState -ne 'Transferred') { throw "BITS job ended in state $($job.JobState): $($job.ErrorDescription)" }
            Complete-BitsTransfer -BitsJob $job
            Write-Log ("Download finished in {0}." -f (Format-Elapsed $clock.Elapsed))
            return
        } catch {
            if ($job) { Remove-BitsTransfer -BitsJob $job -ErrorAction SilentlyContinue }
            if ($_.Exception.Message -like 'Timed out*') { throw }
            Write-Log "BITS didn't work ($($_.Exception.Message)). Trying a direct download instead."
            if (Test-Path $Destination) { Remove-Item $Destination -Force -ErrorAction SilentlyContinue }
        }

        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $req = [Net.HttpWebRequest]::Create($Source)
        $req.Timeout = 60000
        $req.ReadWriteTimeout = 300000   # a stalled connection fails after 5 minutes
        $resp = $req.GetResponse()
        try {
            if ($resp.ResponseUri.Scheme -ne 'https') { throw "Redirected to a non-HTTPS URL ($($resp.ResponseUri.Scheme))." }
            $in = $resp.GetResponseStream()
            try { Copy-StreamWithProgress -InStream $in -Destination $Destination -Total $resp.ContentLength -Clock $clock -Deadline $deadline -ReportSeconds $ReportSeconds }
            finally { $in.Dispose() }
        } finally { $resp.Dispose() }
    } else {
        Write-Log 'Copying from the share.'
        $in = [IO.File]::OpenRead($Source)
        try { Copy-StreamWithProgress -InStream $in -Destination $Destination -Total $in.Length -Clock $clock -Deadline $deadline -ReportSeconds $ReportSeconds }
        finally { $in.Dispose() }
    }
    Write-Log ("Download finished in {0}." -f (Format-Elapsed $clock.Elapsed))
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
        $line = ([Text.Encoding]::UTF8.GetString($buf) -split "`r?`n") | Where-Object { $_ -match '\S' } | Select-Object -Last 1
        $line = ($line -replace '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2},\s*', '') -replace '\s+', ' '
        if ($line.Length -gt 160) { $line = $line.Substring(0, 160) + '...' }
        return $line
    } catch { return $null }
}

function Stop-SetupProcesses {
    foreach ($n in 'setup', 'SetupHost', 'SetupPrep') {
        Get-Process -Name $n -ErrorAction SilentlyContinue | ForEach-Object {
            try { $_.Kill(); Write-Log "  Stopped $($_.Name) (PID $($_.Id))." } catch { Write-Log "  Couldn't stop $($_.Name): $($_.Exception.Message)" }
        }
    }
}

function Get-ArchName {
    param([int]$Code)
    switch ($Code) { 0 { 'x86' } 5 { 'ARM' } 9 { 'x64' } 12 { 'ARM64' } default { "unknown ($Code)" } }
}

# Runs setup.exe with a progress line every 30 seconds and a hard timeout.
# Returns the exit code, or $null if it timed out.
function Invoke-SetupWithProgress {
    param([string]$SetupExe, [string[]]$Arguments, [int]$TimeoutMinutes)

    $setupLog    = 'C:\$WINDOWS.~BT\Sources\Panther\setupact.log'
    $progressKey = 'HKLM:\SYSTEM\Setup\MoSetup\Volatile'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $p  = Start-Process -FilePath $SetupExe -ArgumentList $Arguments -PassThru
    $null = $p.Handle   # cache the handle so ExitCode is available after exit
    $lastPct = $null; $lastLine = $null; $pctSince = $null

    while (-not $p.WaitForExit(30000)) {
        if ($sw.Elapsed.TotalMinutes -ge $TimeoutMinutes) {
            Write-Log "Setup has run for $TimeoutMinutes minutes (-SetupTimeoutMinutes). Stopping it."
            Stop-SetupProcesses
            return $null
        }
        $pct     = (Get-ItemProperty -Path $progressKey -Name SetupProgress -ErrorAction SilentlyContinue).SetupProgress
        $workers = @(Get-Process -Name SetupHost, SetupPrep -ErrorAction SilentlyContinue).Count
        $line    = Get-LogTail -Path $setupLog
        $status  = if ($null -ne $pct) { "$pct% complete" } else { 'starting up' }
        Write-Log ("Setup running: {0}, {1} setup process(es) active [{2}]" -f $status, $workers, (Format-Elapsed $sw.Elapsed))
        if ($line -and $line -ne $lastLine) { Write-Log "  setupact.log: $line" }
        if ($pct -ne $lastPct) { $pctSince = $sw.Elapsed }
        elseif ($pctSince -and ($sw.Elapsed - $pctSince).TotalMinutes -ge 10 -and [int]($sw.Elapsed - $pctSince).TotalSeconds % 600 -lt 30) {
            Write-Log ("  Still at {0}% after {1:N0} minutes. That's normal in some phases (the last 90-100% can take over an hour)." -f $pct, ($sw.Elapsed - $pctSince).TotalMinutes)
        }
        $lastPct = $pct; $lastLine = $line
    }
    Write-Log ("setup.exe finished after {0}." -f (Format-Elapsed $sw.Elapsed))
    return $p.ExitCode
}

# Copies the mounted ISO's contents to a folder with progress lines.
function Copy-MediaWithProgress {
    param([string]$From, [string]$To, [long]$TotalBytes, [int]$ReportSeconds = 15)
    if (Test-Path $To) { Remove-Item $To -Recurse -Force }
    $null = New-Item -ItemType Directory -Path $To -Force
    $sw = [Diagnostics.Stopwatch]::StartNew()
    # "X:\." rather than "X:\": a trailing backslash before a quote escapes the quote.
    $rcArgs = @("`"$From\.`"", "`"$To`"", '/E', '/R:2', '/W:5', '/NP', '/NFL', '/NDL', '/NJH', '/NJS')
    $p = Start-Process -FilePath 'robocopy.exe' -ArgumentList $rcArgs -PassThru -WindowStyle Hidden
    $null = $p.Handle
    while (-not $p.WaitForExit($ReportSeconds * 1000)) {
        $done = [long](Get-ChildItem -LiteralPath $To -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
        if ($TotalBytes -gt 0) {
            Write-Log ("Copying ISO contents: {0}% ({1:N0} of {2:N0} MB) [{3}]" -f [math]::Round([math]::Min($done / $TotalBytes, 1) * 100, 1), ($done / 1MB), ($TotalBytes / 1MB), (Format-Elapsed $sw.Elapsed))
        } else {
            Write-Log ("Copying ISO contents: {0:N0} MB so far [{1}]" -f ($done / 1MB), (Format-Elapsed $sw.Elapsed))
        }
    }
    if ($p.ExitCode -ge 8) { throw "robocopy failed with exit code $($p.ExitCode)." }
    Write-Log ("Copied the ISO contents in {0}." -f (Format-Elapsed $sw.Elapsed))
}

# --- Windows Update pause helpers ---
# The same values Settings > Windows Update > Pause writes. Saved first so they can be put back.
$script:WuPauseKey   = 'HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings'
$script:WuPauseNames = @('PauseUpdatesStartTime', 'PauseUpdatesExpiryTime',
                         'PauseFeatureUpdatesStartTime', 'PauseFeatureUpdatesEndTime',
                         'PauseQualityUpdatesStartTime', 'PauseQualityUpdatesEndTime')

function Get-WuPauseSettings {
    $saved = @{}
    $props = Get-ItemProperty -Path $script:WuPauseKey -ErrorAction SilentlyContinue
    foreach ($n in $script:WuPauseNames) { $saved[$n] = if ($props -and $null -ne $props.$n) { [string]$props.$n } else { $null } }
    return $saved
}

# Returns the expiry time it set, or $null if it couldn't pause.
function Suspend-WindowsUpdate {
    param([int]$Days)
    $start = (Get-Date).ToUniversalTime()
    $end   = $start.AddDays($Days)
    $fmt   = 'yyyy-MM-ddTHH:mm:ssZ'
    $null  = New-Item -Path $script:WuPauseKey -Force -ErrorAction Stop
    foreach ($pair in @(@('PauseUpdatesStartTime', $start), @('PauseUpdatesExpiryTime', $end),
                        @('PauseFeatureUpdatesStartTime', $start), @('PauseFeatureUpdatesEndTime', $end),
                        @('PauseQualityUpdatesStartTime', $start), @('PauseQualityUpdatesEndTime', $end))) {
        Set-ItemProperty -Path $script:WuPauseKey -Name $pair[0] -Value $pair[1].ToString($fmt) -Type String -ErrorAction Stop
    }
    return $end
}

# Puts back the pause settings saved before the run (removes ours if there were none).
function Restore-WindowsUpdatePause {
    param($Saved)
    foreach ($n in $script:WuPauseNames) {
        $v = if ($Saved -is [hashtable]) { $Saved[$n] } elseif ($Saved) { $Saved.$n } else { $null }
        if ($null -ne $v -and "$v" -ne '') { Set-ItemProperty -Path $script:WuPauseKey -Name $n -Value ([string]$v) -Type String -ErrorAction SilentlyContinue }
        else { Remove-ItemProperty -Path $script:WuPauseKey -Name $n -ErrorAction SilentlyContinue }
    }
}

# --- Post-restart check (scheduled task) ---
$script:VerifyTaskName = 'InPlaceRepair-Verify'

# Copies this script to the work folder (locked down to SYSTEM/Administrators, since
# SYSTEM will run it) and registers a task that runs -Verify after the next start.
function Register-VerifyTask {
    $dest = Join-Path $workDir 'Invoke-InPlaceRepair.ps1'
    if (-not $PSCommandPath) { throw "can't find this script's own path to copy it" }
    if ((Resolve-Path $PSCommandPath).Path -ne $dest) { Copy-Item -LiteralPath $PSCommandPath -Destination $dest -Force }
    # Only SYSTEM and Administrators may change the folder, so nobody can swap the script out.
    $acl = (& icacls.exe $workDir /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0) { throw "couldn't lock down $workDir`: $acl" }

    $taskArgs = "-NoProfile -ExecutionPolicy Bypass -File `"$dest`" -Verify -FixBootMenu"
    if ($MinVersion)  { $taskArgs += " -MinVersion $MinVersion" }
    if ($CustomField) { $taskArgs += " -CustomField `"$CustomField`"" }
    $action    = New-ScheduledTaskAction -Execute (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe') -Argument $taskArgs
    $trigger   = New-ScheduledTaskTrigger -AtStartup
    $trigger.Delay = 'PT10M'   # let Windows settle after the upgrade
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 1)
    Register-ScheduledTask -TaskName $script:VerifyTaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings `
        -Description 'Checks the in-place repair after the restart (Invoke-InPlaceRepair -Verify), then deletes itself.' -Force | Out-Null
}

function Unregister-VerifyTask {
    if (Get-ScheduledTask -TaskName $script:VerifyTaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $script:VerifyTaskName -Confirm:$false -ErrorAction SilentlyContinue
        Write-Log 'Removed the post-restart check task (its job is done).'
    }
}

function Get-OsBitLocker {
    if (-not (Get-Command Get-BitLockerVolume -ErrorAction SilentlyContinue)) { return $null }
    try { return Get-BitLockerVolume -MountPoint $env:SystemDrive -ErrorAction Stop } catch { return $null }
}

# --- Boot menu (BCD) helpers ---
# bcdedit's labels are translated on non-English Windows, so these rely only on
# GUIDs and paths. Windows Setup's own entries all reference C:\$WINDOWS.~BT.
$script:BootMgrIds = @('{9dea862c-5cdd-4e70-acc1-f32b344d4795}', '{a5a30fa2-3d06-4e9f-b5f4-a01df9d1fcba}')

function Get-SetupBootEntries {
    $raw = (& bcdedit.exe /enum all /v 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0) { throw "bcdedit /enum failed: $($raw.Trim())" }
    $entries = @()
    # Each entry is "<type>", a line of dashes, then its fields; the first GUID is its identifier.
    foreach ($chunk in (@($raw -split '(?m)^-{5,}\s*$') | Select-Object -Skip 1)) {
        if ($chunk -notmatch '\{[0-9a-fA-F-]{36}\}') { continue }
        $id = $Matches[0].ToLowerInvariant()
        if ($id -in $script:BootMgrIds) { continue }
        if ($chunk -match '\$WINDOWS\.~BT') { $entries += [pscustomobject]@{ Id = $id; Text = $chunk.Trim() } }
    }
    return ,$entries
}

function Test-StagedAwaitingRestart {
    if (-not (Test-Path $stateFile)) { return $false }
    try { $s = Get-Content $stateFile -Raw | ConvertFrom-Json } catch { return $false }
    return ([datetime]$s.StagedAt -gt (Get-CimInstance Win32_OperatingSystem).LastBootUpTime)
}

function Invoke-Bcd {
    param([string[]]$BcdArgs)
    $out = (& bcdedit.exe @BcdArgs 2>&1 | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) { throw "bcdedit $($BcdArgs -join ' ') failed: $out" }
}

# Makes the running Windows the default again and deletes Windows Setup's entries.
# Returns how many entries it deleted.
function Repair-BootMenu {
    $leftovers = Get-SetupBootEntries
    if ($leftovers.Count -eq 0) { Write-Log 'Boot menu is clean: no Windows Setup entries.'; return 0 }

    $cur = (& bcdedit.exe /enum '{current}' /v 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0 -or $cur -notmatch '\{[0-9a-fA-F-]{36}\}') { throw "Couldn't read the running Windows' boot entry: $($cur.Trim())" }
    $curId = $Matches[0].ToLowerInvariant()
    if ($cur -match '\$WINDOWS\.~BT' -or $curId -in $leftovers.Id) { throw 'The running Windows itself boots from $WINDOWS.~BT. Not touching the boot menu.' }
    $curResume = $null
    if ($cur -match '(?m)^resumeobject\s+(\{[0-9a-fA-F-]{36}\})') { $curResume = $Matches[1].ToLowerInvariant() }

    foreach ($e in $leftovers) {
        $desc = ($e.Text -split "`r?`n" | Where-Object { $_ -match '^description\s+' } | Select-Object -First 1) -replace '^description\s+', ''
        Write-Log ("Found leftover entry {0}{1}" -f $e.Id, $(if ($desc) { " ($desc)" } else { '' }))
    }

    $backup = Join-Path $workDir ("BCD-backup-{0:yyyyMMdd-HHmmss}" -f (Get-Date))
    Invoke-Bcd @('/export', $backup)
    if (-not (Test-Path $backup)) { throw 'BCD backup failed.' }
    Write-Log "Backed up the boot configuration to $backup (undo with: bcdedit /import `"$backup`")"

    Invoke-Bcd @('/default', $curId)
    Write-Log "Default boot entry set to the running Windows ($curId)."
    if ($curResume) { Invoke-Bcd @('/set', '{bootmgr}', 'resumeobject', $curResume) }
    else { Write-Log "WARNING: couldn't find the running Windows' resume entry; left the boot manager's resume setting as it was." }
    foreach ($e in $leftovers) { Invoke-Bcd @('/delete', $e.Id, '/f'); Write-Log "Deleted $($e.Id)." }

    $still = Get-SetupBootEntries
    if ($still.Count -gt 0) { throw "$($still.Count) Windows Setup entries are still there: $($still.Id -join ', ')" }
    return $leftovers.Count
}

# --- Preflight ------------------------------------------------------------------
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Host 'Must run as administrator or SYSTEM.'; exit 20 }

if (@($CheckOnly, $CompatScanOnly, $Verify, $RepairBootMenu | Where-Object { $_ }).Count -gt 1) {
    Write-Host 'Use only one of -CheckOnly, -CompatScanOnly, -Verify and -RepairBootMenu.'; exit 32
}
$minVer = $null
if ($MinVersion) {
    $mv = $MinVersion.Trim() -replace '^10\.0\.', ''
    if ($mv -notmatch '^\d+\.\d+$') { Write-Host "-MinVersion must look like 26100.4351 (got '$MinVersion')."; exit 32 }
    $minVer = [version]$mv
}

# Only one run at a time. A global mutex is released automatically if the process dies.
$script:Mutex = New-Object Threading.Mutex($false, 'Global\InPlaceRepair-ComponentStore')
try { $gotLock = $script:Mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $gotLock = $true }
if (-not $gotLock) { $script:Mutex = $null; Exit-With 28 'Another run of this script is already in progress on this device.' }

$cv      = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$build   = [int]$cv.CurrentBuild
$ubr     = [int]$cv.UBR
$current = [version]"$build.$ubr"
$edition = $cv.EditionID
$lang    = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Nls\Language').InstallLanguage
$langTag = ([Globalization.CultureInfo]::GetCultureInfo([Convert]::ToInt32($lang, 16))).Name
$archCode = [int](Get-CimInstance Win32_Processor | Select-Object -First 1).Architecture
$arch    = Get-ArchName $archCode
Write-Log ("Device {0}: build {1} ({2}), edition {3}, {4}, base language {5}" -f $env:COMPUTERNAME, $current, $cv.DisplayVersion, $edition, $arch, $langTag)

# --- Boot menu repair mode ---------------------------------------------------------
if ($RepairBootMenu) {
    if (Get-Process -Name SetupHost, SetupPrep -ErrorAction SilentlyContinue) {
        Exit-With 35 'Windows Setup is running right now. Not touching the boot menu.'
    }
    if (Test-StagedAwaitingRestart) {
        Exit-With 35 'A repair is staged and waiting for its restart, and it needs these boot entries. Restart the device to finish it instead.'
    }
    try { $n = Repair-BootMenu } catch { Exit-With 35 "Boot menu repair failed: $($_.Exception.Message)" }
    if ($n -gt 0) { Exit-With 15 "Removed $n leftover Windows Setup boot entries. The device will now start straight into Windows." }
    Exit-With 15 'Nothing to do: the boot menu has no leftover Windows Setup entries.'
}

# --- Verify mode (run after the restart) -----------------------------------------
if ($Verify) {
    $problems = @()
    $state = $null
    if (Test-Path $stateFile) { $state = Get-Content $stateFile -Raw | ConvertFrom-Json }
    if (-not $minVer -and $state -and $state.MinVersion) { $minVer = [version]$state.MinVersion }
    $osInfo      = Get-CimInstance Win32_OperatingSystem
    $installDate = $osInfo.InstallDate
    $lastBoot    = $osInfo.LastBootUpTime
    $completed   = $false
    $awaitingRestart = $false

    if ($state) {
        $stagedAt = [datetime]$state.StagedAt
        Write-Log ("Setup was staged {0:yyyy-MM-dd HH:mm} on build {1}. Windows install date is now {2:yyyy-MM-dd HH:mm}; last start {3:yyyy-MM-dd HH:mm}." -f $stagedAt, $state.BuildBefore, $installDate, $lastBoot)
        if ($installDate -gt $stagedAt) {
            $completed = $true
            Write-Log 'OK: the in-place repair completed (Windows install date moved forward).'
        } elseif ($lastBoot -lt $stagedAt) {
            $awaitingRestart = $true
            $problems += 'The device has not restarted since setup was staged. Restart it (Restart, not Shut down), then run -Verify again.'
        } else {
            $problems += 'The device has restarted but the repair was not applied: setup rolled back or was interrupted. Logs: C:\$WINDOWS.~BT\Sources\Panther, C:\$WINDOWS.~BT\Sources\Rollback and C:\Windows\Panther\NewOS.'
        }
    } else {
        Write-Log 'No record of a staged repair on this device (state file missing); checking health only.'
    }

    # Leftover setup entries can make the device start into a WinRE "Windows Rollback" loop.
    try {
        $leftover = Get-SetupBootEntries
        if ($leftover.Count -eq 0) { Write-Log 'OK: no leftover Windows Setup entries in the boot menu.' }
        elseif ($awaitingRestart) { Write-Log "Note: $($leftover.Count) Windows Setup boot entries are present; that's expected until the restart." }
        elseif ($FixBootMenu -and -not (Get-Process -Name SetupHost, SetupPrep -ErrorAction SilentlyContinue)) {
            try { $n = Repair-BootMenu; Write-Log "Fixed: removed $n leftover Windows Setup boot entries." }
            catch { $problems += "The boot menu still has Windows Setup entries and removing them failed: $($_.Exception.Message). Run -RepairBootMenu." }
        }
        else { $problems += "The boot menu still has $($leftover.Count) Windows Setup entries from the repair attempt; the device may start into a WinRE 'Windows Rollback' loop. Run this script with -RepairBootMenu." }
    } catch { Write-Log "Couldn't read the boot menu: $($_.Exception.Message)" }

    # The script suspends BitLocker for 3 restarts. Make sure it came back on.
    $bl = Get-OsBitLocker
    if ($bl -and "$($bl.VolumeStatus)" -eq 'FullyEncrypted' -and "$($bl.ProtectionStatus)" -ne 'On') {
        if ($awaitingRestart) {
            Write-Log 'Note: BitLocker is suspended until setup''s restarts are done.'
        } elseif ($state -and $state.BitLockerSuspended) {
            try { Resume-BitLocker -MountPoint $env:SystemDrive -ErrorAction Stop | Out-Null; Write-Log 'BitLocker was still suspended from the repair; resumed it.' }
            catch { $problems += "BitLocker is still suspended and couldn't be resumed: $($_.Exception.Message)" }
        } else {
            $problems += 'BitLocker protection is suspended on the system drive. Resume it with: Resume-BitLocker -MountPoint C:'
        }
    } elseif ($bl) { Write-Log "OK: BitLocker protection is $($bl.ProtectionStatus)." }

    # The script paused Windows Update for the run. Lift it now, unless the restart is still to come.
    if ($state -and $state.UpdatesPaused) {
        if ($awaitingRestart) { Write-Log 'Note: Windows Update stays paused until the restart is done.' }
        else {
            Restore-WindowsUpdatePause -Saved $state.PreviousUpdatePause
            Write-Log 'Windows Update pause from the repair lifted (previous settings restored).'
        }
    }

    if ($minVer) {
        if ($current -ge $minVer) { Write-Log "OK: build $current is at or above $minVer." }
        else { $problems += "Build $current is below the target $minVer. Run Windows Update / your RMM patch scan and check again." }
    }

    $since = if ($state) { [datetime]$state.StagedAt } else { (Get-Date).AddDays(-1) }
    $newFailures = @(Get-WinEvent -FilterHashtable @{ LogName = 'Setup'; Id = 3; StartTime = $since } -ErrorAction SilentlyContinue |
        Where-Object { $_.Message -match 'Status: 0x800f081f' }).Count
    if ($newFailures -gt 0) { $problems += "$newFailures new 0x800f081f staging failure(s) since $($since.ToString('yyyy-MM-dd HH:mm'))." }
    else { Write-Log 'OK: no new 0x800f081f staging failures.' }

    try {
        $health = (Repair-WindowsImage -Online -CheckHealth -ErrorAction Stop).ImageHealthState
        # CheckHealth only reports whether Windows has flagged the store as corrupt; it doesn't
        # check that every component is present. The staging-failure check above is the real test.
        if ("$health" -eq 'Healthy' -and $newFailures -eq 0) { Write-Log 'OK: DISM CheckHealth has no corruption flagged.' }
        elseif ("$health" -eq 'Healthy') { Write-Log 'Note: DISM CheckHealth has no corruption flagged, but that doesn''t prove all components are present: updates are still failing with 0x800f081f (see PROBLEM below).' }
        else { $problems += "DISM CheckHealth reports the component store as $health." }
    } catch {
        Write-Log "Couldn't run DISM CheckHealth: $($_.Exception.Message)"
    }

    if ((Get-CimInstance Win32_ComputerSystem).PartOfDomain) {
        try {
            if (Test-ComputerSecureChannel) { Write-Log 'OK: domain trust (secure channel) is healthy.' }
            else { $problems += 'Domain trust is broken. Fix with: Test-ComputerSecureChannel -Repair -Credential (Get-Credential)' }
        } catch { Write-Log "Couldn't test the domain trust (no domain controller reachable?): $($_.Exception.Message)" }
    }

    if (Test-RebootPending) { Write-Log 'Note: a restart is pending (often normal straight after an upgrade).' }

    # The post-restart task has done its job once the device has restarted (pass or fail).
    if (-not $awaitingRestart) { Unregister-VerifyTask }

    if ($problems.Count -gt 0) {
        $problems | ForEach-Object { Write-Log "PROBLEM: $_" }
        Exit-With 31 ('Verification found problems: ' + ($problems -join ' | '))
    }
    if (Test-Path $stateFile) { Remove-Item $stateFile -Force -ErrorAction SilentlyContinue }
    Exit-With 14 "Verification passed: repair completed, now on build $current."
}

# --- Eligibility --------------------------------------------------------------------
if ($minVer -and $current -ge $minVer) { Exit-With 10 "Already on $current (>= $minVer). Nothing to do." }

$stagingFailures = @(Get-WinEvent -FilterHashtable @{ LogName = 'Setup'; Id = 3; StartTime = (Get-Date).AddDays(-30) } -ErrorAction SilentlyContinue |
    Where-Object { $_.Message -match 'Staged state\. Status: 0x800f081f' }).Count
Write-Log "0x800f081f staging failures in the Setup log (last 30 days): $stagingFailures"

# For information: the Windows Update / RMM-facing codes. These alone don't prove
# component store damage, so they don't trigger the repair by themselves.
try {
    $searcher = (New-Object -ComObject Microsoft.Update.Session).CreateUpdateSearcher()
    $count = $searcher.GetTotalHistoryCount()
    if ($count -gt 0) {
        $cutoff = (Get-Date).AddDays(-30)
        $wuFails = @($searcher.QueryHistory(0, [math]::Min($count, 200)) | Where-Object {
            $_.Date -gt $cutoff -and $_.ResultCode -eq 4 -and ('0x{0:X8}' -f $_.HResult) -in '0x80240035', '0x80240022' })
        Write-Log "Windows Update failures with 0x80240035/0x80240022 (last 30 days): $($wuFails.Count)"
    }
} catch {
    Write-Log "Couldn't read Windows Update history: $($_.Exception.Message)"
}

if ($stagingFailures -eq 0 -and -not $Force) {
    Exit-With 11 'No 0x800f081f staging failures found; this device may have a different problem. Use -Force to run anyway.'
}

$freeGB = [math]::Round((Get-PSDrive -Name ($env:SystemDrive.TrimEnd(':'))).Free / 1GB, 1)
Write-Log "Free space on ${env:SystemDrive}: $freeGB GB"
if ($freeGB -lt 40) { Exit-With 21 'Less than 40 GB free (ISO + a copy of its contents + setup need about 40 GB).' }

$battery = Get-CimInstance -ClassName Win32_Battery -ErrorAction SilentlyContinue
if ($battery -and ($battery | Where-Object { $_.BatteryStatus -eq 1 })) {
    Exit-With 22 'Device is on battery. Plug it in and run again.'
}

if (Test-RebootPending) {
    if ($IgnorePendingRestart) { Write-Log 'WARNING: a restart is pending; continuing because -IgnorePendingRestart is set.' }
    else { Exit-With 29 'A restart is pending. Restart the device and run again (or use -IgnorePendingRestart).' }
}

if (Get-Process -Name SetupHost, SetupPrep -ErrorAction SilentlyContinue) {
    Exit-With 28 'Windows Setup is already running on this device (another upgrade or repair in progress).'
}
if (Test-StagedAwaitingRestart) {
    Exit-With 28 'A repair is already staged and waiting for a restart. Restart the device to finish it, then run -Verify.'
}
try {
    $leftover = Get-SetupBootEntries
    if ($leftover.Count -gt 0) {
        Exit-With 33 "The boot menu still has $($leftover.Count) Windows Setup entries from an earlier attempt (these can cause a WinRE 'Windows Rollback' loop). Run this script with -RepairBootMenu, restart, then try again."
    }
    Write-Log 'Boot menu: no leftover Windows Setup entries.'
} catch {
    Write-Log "WARNING: couldn't read the boot menu ($($_.Exception.Message))."
}

# --- Pick the ISO and its expected hash ---------------------------------------------
$expectedHash = $null
$hashMap = @{}
if ($IsoSha256 -is [string] -and $IsoSha256.Trim() -match '^[0-9A-Fa-f]{64}$') { $expectedHash = $IsoSha256.Trim() }
elseif ($IsoSha256) { $hashMap = ConvertTo-LanguageMap -Value $IsoSha256 -Name '-IsoSha256' }

if (-not $IsoSource) {
    if (-not $IsoByLanguage) { Exit-With 32 'No ISO given. Pass -IsoSource or -IsoByLanguage.' }
    $map = ConvertTo-LanguageMap -Value $IsoByLanguage -Name '-IsoByLanguage'
    $IsoSource = Get-MapValue -Map $map -Key $langTag
    if (-not $IsoSource) {
        Exit-With 26 ("No ISO configured for base language {0} (InstallLanguage {1}). Configured: {2}" -f $langTag, $lang, (($map.Keys | Sort-Object) -join ', '))
    }
    Write-Log "Using the $langTag ISO."
}
if (-not $expectedHash -and $hashMap.Count -gt 0) { $expectedHash = Get-MapValue -Map $hashMap -Key $langTag }
if ($expectedHash -and $expectedHash -notmatch '^[0-9A-Fa-f]{64}$') { Exit-With 32 "The SHA-256 for $langTag isn't a valid 64-character hash." }

if ($IsoSource -match '^http://') { Exit-With 32 'Plain HTTP is not allowed. Use an HTTPS URL or a UNC path (\\server\share\file.iso).' }
if ($IsoSource -notmatch '^(https://|\\\\)') { Exit-With 32 "ISO source must be an HTTPS URL or a UNC path (got '$IsoSource')." }

$isoName = ($IsoSource -split '[?#]')[0] -split '[/\\]' | Select-Object -Last 1
Write-Log "ISO source: $isoName"

# Show the link's shape (length and parameter names, never their values) so a link that
# arrived cut short (e.g. an RMM dropping everything after the first '&') is easy to spot.
if ($IsoSource -match '^https://') {
    # Some RMMs cut a value at the first '&'. A link pasted with each '&' written as %26
    # gets through intact; turn those back into '&' here. (%26 never appears in Microsoft's
    # signed parts, which are base64.)
    if ($IsoSource -match '\?' -and $IsoSource -notmatch '&' -and $IsoSource -match '%26') {
        $IsoSource = $IsoSource -replace '%26', '&'
        Write-Log "Turned %26 back into '&' in the link."
    }
    $q = if ($IsoSource -match '\?(.*)$') { $Matches[1] } else { '' }
    $paramNames = @($q -split '&' | Where-Object { $_ } | ForEach-Object { ($_ -split '=', 2)[0] })
    Write-Log ("Link: {0} characters, parameters: {1}" -f $IsoSource.Length, $(if ($paramNames) { $paramNames -join ', ' } else { 'none' }))
    if ($IsoSource -match '^https://[^/]*\.microsoft\.com/' -and $q -and $IsoSource -notmatch '[?&]P1=\d+') {
        Exit-With 23 "The download link looks cut off: it has no P1/P2 parts, so Microsoft will refuse it (403). The tool that passed it on probably dropped everything after the first '&'. Paste the link with every '&' replaced by %26, or use a link with no '&' in it, or a UNC path."
    }
}

# Microsoft download links carry their expiry in P1 (Unix time). Catch expired ones early.
if ($IsoSource -match '[?&]P1=(\d+)') {
    $expires = [DateTimeOffset]::FromUnixTimeSeconds([long]$Matches[1]).UtcDateTime
    Write-Log ("Download link expires {0:yyyy-MM-dd HH:mm} UTC" -f $expires)
    if ($expires -lt (Get-Date).ToUniversalTime().AddMinutes(30)) {
        Exit-With 23 'The download link has expired (or expires within 30 minutes). Get a fresh link.'
    }
}

if (-not $expectedHash) {
    if ($SkipHashCheck) { Write-Log 'WARNING: no SHA-256 given and -SkipHashCheck set; the ISO contents will not be verified (setup.exe signature is still checked).' }
    else { Exit-With 27 "No SHA-256 hash given for the $langTag ISO. Pass -IsoSha256 (recommended) or -SkipHashCheck." }
}

if ($CheckOnly) { Exit-With 12 'Device qualifies for the in-place repair. -CheckOnly set, so stopping here.' }

# --- Get and verify the ISO ---------------------------------------------------------------
function Test-IsoHash {
    if (-not $expectedHash) { return $true }
    Write-Log 'Checking the ISO''s SHA-256 (takes a minute or two) ...'
    $actual = (Get-FileHash -Path $isoPath -Algorithm SHA256).Hash
    if ($actual -eq $expectedHash.ToUpperInvariant()) { Write-Log 'SHA-256 matches.'; return $true }
    Write-Log "SHA-256 MISMATCH. Expected $($expectedHash.ToUpperInvariant()), got $actual."
    return $false
}

try {
    $haveCached = (Test-Path $isoPath) -and (Test-Path $isoMarker) -and ((Get-Content $isoMarker -Raw).Trim() -eq $isoName)
    if ($haveCached -and $expectedHash) {
        Write-Log "Found a cached $isoName from an earlier run."
        if (-not (Test-IsoHash)) { Write-Log 'Cached ISO failed the hash check; downloading again.'; $haveCached = $false }
    } elseif ($haveCached) {
        Write-Log "Found a cached $isoName, but without a hash it can't be verified; downloading again."
        $haveCached = $false
    }

    if (-not $haveCached) {
        foreach ($f in $isoPath, $isoMarker) { if (Test-Path $f) { Remove-Item $f -Force } }
        Write-Log "Getting $isoName (about 8-9 GB). Progress every 15 seconds; timeout $DownloadTimeoutMinutes minutes."
        Get-IsoWithProgress -Source $IsoSource -Destination $isoPath -TimeoutMinutes $DownloadTimeoutMinutes
        if (-not (Test-IsoHash)) {
            Remove-Item $isoPath -Force -ErrorAction SilentlyContinue
            Exit-With 27 'The downloaded ISO does not match the expected SHA-256. It has been deleted.'
        }
        Set-Content -Path $isoMarker -Value $isoName
    }
    $sizeGB = [math]::Round((Get-Item $isoPath).Length / 1GB, 2)
    Write-Log "ISO ready: $sizeGB GB"
    if ($sizeGB -lt 3) { throw "ISO is only $sizeGB GB; the copy is probably incomplete." }
} catch {
    if (Test-Path $isoPath) { Remove-Item $isoPath -Force -ErrorAction SilentlyContinue }
    Exit-With 23 "Couldn't get the ISO: $($_.Exception.Message)"
}

# --- Copy the ISO's contents to a folder and check they match the device -----------------
# Setup runs from this folder, not the mounted ISO: with a "DVD" attached, BitLocker can
# refuse to reseal to the TPM (0x80310030, bootable media detected) during setup.
$mediaDir = Join-Path $workDir 'Media'
function Remove-Media {
    if (Test-Path $mediaDir) {
        Remove-Item -LiteralPath $mediaDir -Recurse -Force -ErrorAction SilentlyContinue
        if (Test-Path $mediaDir) { Write-Log "WARNING: couldn't fully delete $mediaDir. Delete it manually to free about 8-9 GB." }
    }
}

$mounted = $false
try {
    Write-Log 'Mounting the ISO ...'
    $img = Mount-DiskImage -ImagePath $isoPath -PassThru
    $mounted = $true
    $vol = $img | Get-Volume
    $drive = ($vol.DriveLetter | Select-Object -First 1) + ':'
    Write-Log "ISO mounted as $drive. Copying its contents to $mediaDir (progress every 15 seconds) ..."
    Copy-MediaWithProgress -From $drive -To $mediaDir -TotalBytes ([long]$vol.Size - [long]$vol.SizeRemaining)
    Dismount-DiskImage -ImagePath $isoPath | Out-Null
    $mounted = $false
    Write-Log 'ISO dismounted. Checking setup.exe and the Windows image ...'

    $setupExe = Join-Path $mediaDir 'setup.exe'
    if (-not (Test-Path $setupExe)) { throw 'No setup.exe on the ISO.' }
    $sig = Get-AuthenticodeSignature -FilePath $setupExe
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
        Remove-Media
        Exit-With 27 ("setup.exe signature check failed: status {0}, signer {1}" -f $sig.Status, $sig.SignerCertificate.Subject)
    }
    Write-Log 'setup.exe is signed by Microsoft.'

    $imageFile = @("$mediaDir\sources\install.wim", "$mediaDir\sources\install.esd") | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $imageFile) { throw 'No install.wim or install.esd on the ISO.' }

    $match = $null
    foreach ($i in Get-WindowsImage -ImagePath $imageFile) {
        $info = Get-WindowsImage -ImagePath $imageFile -Index $i.ImageIndex
        if ($info.EditionId -eq $edition) { $match = $info; break }
    }
    if (-not $match) { throw "ISO has no $edition edition." }

    $isoBuild = [int]$match.Version.Split('.')[2]
    $isoArch  = Get-ArchName ([int]$match.Architecture)
    $isoLangs = $match.Languages -join ','
    Write-Log ("ISO image: {0}, version {1}, {2}, languages {3}" -f $match.ImageName, $match.Version, $isoArch, $isoLangs)

    if ($isoArch -ne $arch)                     { throw "ISO is $isoArch but the device is $arch." }
    if ($isoBuild -lt $build)                   { throw "ISO build $isoBuild is older than the device ($build)." }
    if ($isoBuild -gt $build -and -not $AllowFeatureUpgrade) {
        throw "ISO build $isoBuild is newer than the device ($build). That would be a feature upgrade, not a repair. Use matching media, or -AllowFeatureUpgrade if that's intended."
    }
    if ($match.Languages -notcontains $langTag) { throw "ISO language ($isoLangs) doesn't match the device ($langTag); apps and files can't be kept." }
    Write-Log 'ISO matches this device.'
} catch {
    if ($mounted) { Dismount-DiskImage -ImagePath $isoPath -ErrorAction SilentlyContinue | Out-Null }
    Remove-Media
    Exit-With 24 "Copying or checking the ISO failed: $($_.Exception.Message)"
}

$known = @{
    '0xC1900208' = 'Compatibility block: an app or driver is blocking the upgrade.'
    '0xC1900204' = 'Migration choice not available: ISO edition or language mismatch.'
    '0xC1900107' = 'A previous upgrade is still pending cleanup; restart and try again.'
    '0xC1900200' = 'Device does not meet the minimum requirements.'
    '0xC190020E' = 'Not enough free disk space.'
    '0xC1900101' = 'Driver error during setup (often a storage, network or security driver).'
}

# --- Compatibility scan only -------------------------------------------------------
if ($CompatScanOnly) {
    $scanArgs = @('/auto', 'upgrade', '/quiet', '/eula', 'accept', '/compat', 'scanonly',
                  '/dynamicupdate', 'disable', '/copylogs', "`"$setupLogDir`"")
    Write-Log "Running the compatibility scan: setup.exe $($scanArgs -join ' ')"
    $code = Invoke-SetupWithProgress -SetupExe $setupExe -Arguments $scanArgs -TimeoutMinutes $SetupTimeoutMinutes
    Remove-Media
    if ($null -eq $code) { Exit-With 30 'The compatibility scan timed out and was stopped.' }
    $hex = '0x{0:X8}' -f $code
    if ($hex -eq '0xC1900210') { Exit-With 13 'Compatibility scan passed: no problems found. The verified ISO is cached for the real run.' }
    $reason = if ($known.ContainsKey($hex)) { $known[$hex] } else { 'See setupact.log / SetupLogs for details.' }
    Exit-With 25 "Compatibility scan found a problem: $hex. $reason Logs: $setupLogDir"
}

# --- Suspend BitLocker ----------------------------------------------------------------
# Setup normally does this itself by resealing to the TPM. When that fails, setup's
# restarts can hit BitLocker recovery or roll back. Suspending it ourselves for 3 restarts
# avoids depending on that; it resumes automatically after the third restart.
$blSuspended = $false
$bl = Get-OsBitLocker
if ($bl -and "$($bl.ProtectionStatus)" -eq 'On') {
    try {
        Suspend-BitLocker -MountPoint $env:SystemDrive -RebootCount 3 -ErrorAction Stop | Out-Null
        $blSuspended = $true
        Write-Log 'BitLocker suspended for the next 3 restarts (it resumes automatically; resumed straight away if setup fails).'
    } catch {
        Remove-Media
        Exit-With 34 "Couldn't suspend BitLocker: $($_.Exception.Message)"
    }
} elseif ($bl) {
    Write-Log "BitLocker protection is $($bl.ProtectionStatus); nothing to suspend."
}

function Resume-OsBitLocker {
    if (-not $blSuspended) { return }
    try { Resume-BitLocker -MountPoint $env:SystemDrive -ErrorAction Stop | Out-Null; Write-Log 'BitLocker resumed.' }
    catch { Write-Log "WARNING: couldn't resume BitLocker ($($_.Exception.Message)). Resume it manually: Resume-BitLocker -MountPoint $env:SystemDrive" }
}

# --- Pause Windows Update ---------------------------------------------------------------
# Otherwise Windows Update can start its own setup run while the repair is staged, which
# replaces the staged repair (there's only one C:\$WINDOWS.~BT) and rolls back if interrupted.
$wuPaused = $false
$wuSaved  = $null
if ($PauseUpdatesDays -gt 0) {
    try {
        $wuSaved  = Get-WuPauseSettings
        $until    = Suspend-WindowsUpdate -Days $PauseUpdatesDays
        $wuPaused = $true
        Write-Log ("Windows Update paused until {0:yyyy-MM-dd HH:mm} UTC so it can't start its own setup run on top of the repair. -Verify lifts the pause." -f $until)
    } catch {
        Write-Log "WARNING: couldn't pause Windows Update ($($_.Exception.Message)). Restart promptly after staging (use -Reboot)."
    }
} else {
    Write-Log 'Not pausing Windows Update (-PauseUpdatesDays 0). Restart promptly after staging so it can''t replace the repair.'
}

function Resume-WindowsUpdatePause {
    if (-not $wuPaused) { return }
    Restore-WindowsUpdatePause -Saved $wuSaved
    Write-Log 'Windows Update pause lifted (previous settings restored).'
}

# --- Run setup --------------------------------------------------------------------
# Always /noreboot: the script does the restart itself (with -Reboot), so it can warn
# the user and force it past apps that would otherwise cancel it.
$setupArgs = @(
    '/auto', 'upgrade', '/quiet', '/eula', 'accept',
    '/dynamicupdate', 'enable', '/compat', 'ignorewarning',
    '/showoobe', 'none', '/noreboot', '/copylogs', "`"$setupLogDir`""
)

Write-Log "Running setup.exe $($setupArgs -join ' ')"
Write-Log "This can take up to about 3 hours before the restart. Progress every 30 seconds; timeout $SetupTimeoutMinutes minutes."
$code = Invoke-SetupWithProgress -SetupExe $setupExe -Arguments $setupArgs -TimeoutMinutes $SetupTimeoutMinutes

# Setup has copied what it needs into C:\$WINDOWS.~BT, so the media copy can go either way.
Remove-Media

if ($null -eq $code) {
    Resume-OsBitLocker
    Resume-WindowsUpdatePause
    Exit-With 30 "Setup timed out after $SetupTimeoutMinutes minutes and was stopped. Nothing was applied; the ISO is kept for a re-run."
}

$hex = '0x{0:X8}' -f $code
Write-Log "setup.exe exit code $code ($hex)"

# setup.exe returns 0 on success, or 3 when it's staged and waiting for a restart.
if ($code -in 0, 3) {
    @{ StagedAt = (Get-Date).ToString('o'); BuildBefore = "$current"; Iso = $isoName; BitLockerSuspended = $blSuspended
       UpdatesPaused = $wuPaused; PreviousUpdatePause = $wuSaved; MinVersion = $MinVersion } |
        ConvertTo-Json -Depth 3 | Set-Content -Path $stateFile
    $next = 'After the restart, run this script with -Verify to confirm the repair.'
    if (-not $NoAutoVerify) {
        try {
            Register-VerifyTask
            $next = "The '$script:VerifyTaskName' task will run -Verify automatically 10 minutes after Windows is back$(if ($CustomField) { " and write the result to custom field '$CustomField'" }), then delete itself."
            Write-Log "Registered the post-restart check task '$script:VerifyTaskName'."
        } catch {
            Write-Log "WARNING: couldn't register the post-restart check ($($_.Exception.Message)). Run -Verify manually after the restart."
        }
    }
    try {
        $isoGB = [math]::Round((Get-Item $isoPath).Length / 1GB, 1)
        Remove-Item -Path $isoPath, $isoMarker -Force -ErrorAction Stop
        Write-Log "Deleted the ISO ($isoGB GB freed)."
    } catch {
        Write-Log "WARNING: couldn't delete the ISO at $isoPath ($($_.Exception.Message)). Delete it manually to free about 8-9 GB."
    }
    if ($Reboot) {
        $msg = "IT maintenance: this PC will restart in $RebootDelayMinutes minute(s) to finish a Windows repair. Please save your work. After the restart the repair takes 30-60 minutes; leave the PC plugged in and don't turn it off."
        $out = (& shutdown.exe /r /f /t ($RebootDelayMinutes * 60) /d p:4:1 /c $msg 2>&1 | Out-String).Trim()
        if ($LASTEXITCODE -eq 0) {
            Exit-With 0 "Setup staged. Restart scheduled in $RebootDelayMinutes minute(s) (forced; the user has been warned). The repair finishes after the restart (30-60 minutes, several restarts). $next"
        }
        Write-Log "WARNING: couldn't schedule the restart ($out)."
    }
    Exit-With 0 "Setup staged. Restart the device to finish: Restart, not Shut down (30-60 minutes, several restarts). BitLocker stays suspended until then. $next"
}

Resume-OsBitLocker
Resume-WindowsUpdatePause
$reason = if ($known.ContainsKey($hex)) { $known[$hex] } else { 'See setupact.log for details.' }
Exit-With 25 ("Setup failed with {0}: {1} Logs: {2} and C:\`$WINDOWS.~BT\Sources\Panther\setupact.log" -f $hex, $reason, $setupLogDir)
