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
                       device is healthy.

    Safety checks before setup runs:
      - Only one run at a time (system-wide lock; also exits if setup is running).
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

.PARAMETER Reboot
    Let setup restart the device automatically when it's ready.

.NOTES
    Allow an RMM script timeout of at least 5 hours (download + up to
    -SetupTimeoutMinutes for setup). Windows PowerShell 5.1. Relaunches itself
    in 64-bit PowerShell if started from a 32-bit RMM agent.

    Exit codes:
      0   Setup staged; restart to finish (automatic with -Reboot)
      10  Skipped: already at or above -MinVersion
      11  Skipped: no 0x800f081f staging failures found (use -Force)
      12  -CheckOnly: device qualifies, nothing done
      13  -CompatScanOnly: no compatibility problems found
      14  -Verify: repair completed and device is healthy
      20  Not running as administrator/SYSTEM
      21  Not enough free disk space
      22  On battery
      23  ISO download/copy failed, timed out, or link expired
      24  ISO doesn't match this device (build, edition, architecture or language)
      25  Setup reported an error (see log and SetupLogs folder)
      26  No ISO configured for this device's base language
      27  ISO integrity failure: hash missing/mismatched, or setup.exe signature invalid
      28  Another repair is already running on this device
      29  A restart is pending; restart and run again (or -IgnorePendingRestart)
      30  Setup timed out and was stopped
      31  -Verify: repair not completed or device not healthy (see log)
      32  Invalid parameters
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
    [switch]$Force,
    [switch]$Reboot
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

function Exit-With {
    param([int]$Code, [string]$Message)
    Write-Log $Message
    Write-Log "Exit code $Code"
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

# --- Preflight ------------------------------------------------------------------
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Host 'Must run as administrator or SYSTEM.'; exit 20 }

if (@($CheckOnly, $CompatScanOnly, $Verify | Where-Object { $_ }).Count -gt 1) {
    Write-Host 'Use only one of -CheckOnly, -CompatScanOnly and -Verify.'; exit 32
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

# --- Verify mode (run after the restart) -----------------------------------------
if ($Verify) {
    $problems = @()
    $state = $null
    if (Test-Path $stateFile) { $state = Get-Content $stateFile -Raw | ConvertFrom-Json }
    $installDate = (Get-CimInstance Win32_OperatingSystem).InstallDate

    if ($state) {
        $stagedAt = [datetime]$state.StagedAt
        Write-Log ("Setup was staged {0:yyyy-MM-dd HH:mm} on build {1}. Windows install date is now {2:yyyy-MM-dd HH:mm}." -f $stagedAt, $state.BuildBefore, $installDate)
        if ($installDate -gt $stagedAt) {
            Write-Log 'OK: the in-place repair completed (Windows install date moved forward).'
        } elseif (Test-Path 'C:\$WINDOWS.~BT\Sources\Rollback') {
            $problems += 'Setup rolled back. See C:\$WINDOWS.~BT\Sources\Rollback and setupact.log.'
        } else {
            $problems += 'The repair has not been applied yet. Has the device been restarted since setup finished?'
        }
    } else {
        Write-Log 'No record of a staged repair on this device (state file missing); checking health only.'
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
        if ("$health" -eq 'Healthy') { Write-Log 'OK: component store is healthy (DISM CheckHealth).' }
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

    if ($problems.Count -gt 0) {
        $problems | ForEach-Object { Write-Log "PROBLEM: $_" }
        Exit-With 31 'Verification found problems (see above).'
    }
    if (Test-Path $stateFile) { Remove-Item $stateFile -Force -ErrorAction SilentlyContinue }
    Exit-With 14 'Verification passed.'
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
if ($freeGB -lt 30) { Exit-With 21 'Less than 30 GB free (ISO + setup need about 30 GB).' }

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

# --- Mount and check the ISO matches the device ---------------------------------------
$mounted = $false
try {
    Write-Log 'Mounting the ISO ...'
    $img = Mount-DiskImage -ImagePath $isoPath -PassThru
    $mounted = $true
    $drive = (($img | Get-Volume).DriveLetter | Select-Object -First 1) + ':'
    Write-Log "ISO mounted as $drive. Checking setup.exe and the Windows image ..."

    $setupExe = "$drive\setup.exe"
    $sig = Get-AuthenticodeSignature -FilePath $setupExe
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
        Dismount-DiskImage -ImagePath $isoPath | Out-Null; $mounted = $false
        Exit-With 27 ("setup.exe signature check failed: status {0}, signer {1}" -f $sig.Status, $sig.SignerCertificate.Subject)
    }
    Write-Log 'setup.exe is signed by Microsoft.'

    $imageFile = @("$drive\sources\install.wim", "$drive\sources\install.esd") | Where-Object { Test-Path $_ } | Select-Object -First 1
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
    if ($mounted) { Dismount-DiskImage -ImagePath $isoPath | Out-Null }
    Exit-With 24 "ISO check failed: $($_.Exception.Message)"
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
    Dismount-DiskImage -ImagePath $isoPath | Out-Null
    if ($null -eq $code) { Exit-With 30 'The compatibility scan timed out and was stopped.' }
    $hex = '0x{0:X8}' -f $code
    if ($hex -eq '0xC1900210') { Exit-With 13 'Compatibility scan passed: no problems found. The verified ISO is cached for the real run.' }
    $reason = if ($known.ContainsKey($hex)) { $known[$hex] } else { 'See setupact.log / SetupLogs for details.' }
    Exit-With 25 "Compatibility scan found a problem: $hex. $reason Logs: $setupLogDir"
}

# --- Run setup --------------------------------------------------------------------
$setupArgs = @(
    '/auto', 'upgrade', '/quiet', '/eula', 'accept',
    '/dynamicupdate', 'enable', '/compat', 'ignorewarning',
    '/showoobe', 'none', '/copylogs', "`"$setupLogDir`""
)
if (-not $Reboot) { $setupArgs += '/noreboot' }

Write-Log "Running setup.exe $($setupArgs -join ' ')"
Write-Log "This can take up to about 3 hours before the restart. Progress every 30 seconds; timeout $SetupTimeoutMinutes minutes."
$code = Invoke-SetupWithProgress -SetupExe $setupExe -Arguments $setupArgs -TimeoutMinutes $SetupTimeoutMinutes

if ((Get-DiskImage -ImagePath $isoPath -ErrorAction SilentlyContinue).Attached) { Dismount-DiskImage -ImagePath $isoPath | Out-Null }

if ($null -eq $code) {
    Exit-With 30 "Setup timed out after $SetupTimeoutMinutes minutes and was stopped. Nothing was applied; the ISO is kept for a re-run."
}

$hex = '0x{0:X8}' -f $code
Write-Log "setup.exe exit code $code ($hex)"

# setup.exe returns 0 on success, or 3 when it's staged and waiting for a restart.
if ($code -in 0, 3) {
    @{ StagedAt = (Get-Date).ToString('o'); BuildBefore = "$current"; Iso = $isoName } |
        ConvertTo-Json | Set-Content -Path $stateFile
    try {
        $isoGB = [math]::Round((Get-Item $isoPath).Length / 1GB, 1)
        Remove-Item -Path $isoPath, $isoMarker -Force -ErrorAction Stop
        Write-Log "Deleted the ISO ($isoGB GB freed)."
    } catch {
        Write-Log "WARNING: couldn't delete the ISO at $isoPath ($($_.Exception.Message)). Delete it manually to free about 8-9 GB."
    }
    $next = 'After the restart, run this script with -Verify to confirm the repair.'
    if ($Reboot) { Exit-With 0 "Setup staged. The device will restart to finish (30-60 minutes, several restarts). $next" }
    Exit-With 0 "Setup staged. Restart the device to finish (30-60 minutes, several restarts). $next"
}

$reason = if ($known.ContainsKey($hex)) { $known[$hex] } else { 'See setupact.log for details.' }
Exit-With 25 ("Setup failed with {0}: {1} Logs: {2} and C:\`$WINDOWS.~BT\Sources\Panther\setupact.log" -f $hex, $reason, $setupLogDir)
