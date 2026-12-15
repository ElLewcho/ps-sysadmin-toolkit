<#
.SYNOPSIS
    Repairs the Windows component store, then optionally retries a failed update.

.DESCRIPTION
    For devices where updates fail with 0x80240035 / 0x80240022 in Windows Update
    and 0x800f081f underneath (missing component store files).

    Steps:
      1. DISM /ScanHealth     - records the corruption state before the repair.
      2. DISM /RestoreHealth  - downloads replacement files from Windows Update.
      3. DISM /ScanHealth     - confirms the store is healthy.
      4. If -KB is given, searches Windows Update for that KB and installs it.

    It never restarts the device. If a restart is needed, it says so and exits 0.

    Run it as administrator or SYSTEM (e.g. from an RMM tool). Allow at least
    90 minutes: RestoreHealth alone can take 30 minutes or more.

    If this doesn't fix it, use Invoke-InPlaceRepair (same repository).

.PARAMETER KB
    Optional. The KB number to retry after the repair, with or without the
    "KB" prefix (e.g. 5043080 or KB5043080). Leave it out to repair only.

.PARAMETER SkipUpdate
    Repair only, even if -KB is given.

.EXAMPLE
    .\Repair-ComponentStore.ps1 -KB 5043080

.EXAMPLE
    .\Repair-ComponentStore.ps1

.NOTES
    Exit codes:
      0  Repaired, update installed or already present (check log for restart)
      1  Not running as administrator/SYSTEM
      2  RestoreHealth failed: do an in-place repair (Invoke-InPlaceRepair, or
           Settings > System > Recovery > Fix problems using Windows Update)
      3  Store repaired, but the update wasn't offered by Windows Update
      4  Store repaired, but the update failed to download or install
    Log: C:\ProgramData\ComponentStoreRepair\<timestamp>.log
#>
[CmdletBinding()]
param(
    [string]$KB,
    [switch]$SkipUpdate
)

$ErrorActionPreference = 'Stop'
$KB = ($KB -replace '^\s*KB', '').Trim()

$logDir  = Join-Path $env:ProgramData 'ComponentStoreRepair'
$null    = New-Item -ItemType Directory -Path $logDir -Force
$logFile = Join-Path $logDir ("{0:yyyyMMdd-HHmmss}.log" -f (Get-Date))

function Write-Log {
    param([string]$Message)
    $line = "{0:yyyy-MM-dd HH:mm:ss}  {1}" -f (Get-Date), $Message
    # Write-Host, not Write-Output, so log lines don't leak into function return values.
    Write-Host $line
    Add-Content -Path $logFile -Value $line
}

function Invoke-Dism {
    param([string]$Operation)
    Write-Log "Running DISM /$Operation ..."
    $out = & "$env:SystemRoot\System32\dism.exe" /Online /Cleanup-Image "/$Operation" /NoRestart 2>&1
    $code = $LASTEXITCODE
    $out | Where-Object { $_ -match '\S' -and $_ -notmatch '^\[=*' } | ForEach-Object { Add-Content -Path $logFile -Value "    $_" }
    $summary = ($out | Where-Object { $_ -match 'component store|operation completed|Error:' }) -join ' / '
    Write-Log ("DISM /{0} exit code {1} (0x{1:X8}). {2}" -f $Operation, $code, $summary)
    return [pscustomobject]@{ ExitCode = $code; Output = ($out -join "`n") }
}

function Test-RebootPending {
    $cbs = Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
    $wu  = Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
    return ($cbs -or $wu)
}

# --- Preflight --------------------------------------------------------------
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Output 'This script must run as administrator or SYSTEM.'
    exit 1
}

$cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
Write-Log ("Device {0}, build {1}.{2} ({3}). Log: {4}" -f $env:COMPUTERNAME, $cv.CurrentBuild, $cv.UBR, $cv.DisplayVersion, $logFile)

$freeGB = [math]::Round((Get-PSDrive -Name ($env:SystemDrive.TrimEnd(':'))).Free / 1GB, 1)
Write-Log "Free space on ${env:SystemDrive}: $freeGB GB"
if ($freeGB -lt 15) { Write-Log 'WARNING: less than 15 GB free; the repair or update may fail for lack of space.' }

if (Test-RebootPending) {
    Write-Log 'WARNING: a restart is already pending. If the repair fails, restart and run this again.'
}

# Make sure the services the repair needs are running.
foreach ($svc in 'wuauserv', 'bits', 'cryptsvc', 'TrustedInstaller') {
    try {
        $s = Get-Service -Name $svc
        if ($s.Status -ne 'Running') {
            Write-Log "Starting service $svc"
            Start-Service -Name $svc
        }
    } catch {
        Write-Log "WARNING: couldn't start ${svc}: $($_.Exception.Message)"
    }
}

# --- 1-3. Repair the component store ---------------------------------------
$null = Invoke-Dism -Operation 'ScanHealth'

$restore = Invoke-Dism -Operation 'RestoreHealth'
if ($restore.ExitCode -ne 0) {
    Write-Log 'RestoreHealth failed. Windows Update could not supply the missing files.'
    Write-Log 'Next step: Settings > System > Recovery > Fix problems using Windows Update > Reinstall now'
    Write-Log '(keeps apps and files), or an in-place upgrade from matching install media.'
    Write-Log "Details are in $env:SystemRoot\Logs\DISM\dism.log and $env:SystemRoot\Logs\CBS\CBS.log."
    exit 2
}

$verify = Invoke-Dism -Operation 'ScanHealth'
if ($verify.Output -notmatch 'No component store corruption detected') {
    Write-Log 'WARNING: ScanHealth still reports a problem after RestoreHealth. Trying the update anyway.'
}

if ($SkipUpdate -or -not $KB) {
    Write-Log 'Repair finished. No update to retry (no -KB given, or -SkipUpdate set).'
    exit 0
}

# --- 4. Retry the update through the Windows Update Agent -------------------
if (Get-HotFix -Id "KB$KB" -ErrorAction SilentlyContinue) {
    Write-Log "KB$KB is already installed."
    exit 0
}

$resultNames = @{ 0 = 'NotStarted'; 1 = 'InProgress'; 2 = 'Succeeded'; 3 = 'SucceededWithErrors'; 4 = 'Failed'; 5 = 'Aborted' }

try {
    $session = New-Object -ComObject Microsoft.Update.Session
    $session.ClientApplicationID = 'ComponentStoreRepair script'

    Write-Log "Searching Windows Update for KB$KB ..."
    $searcher = $session.CreateUpdateSearcher()
    $searcher.ServerSelection = 2   # ssWindowsUpdate: search Microsoft directly
    $found = $searcher.Search("IsInstalled=0 and Type='Software' and IsHidden=0")

    $toInstall = New-Object -ComObject Microsoft.Update.UpdateColl
    foreach ($u in $found.Updates) {
        if ($u.KBArticleIDs -contains $KB) {
            if (-not $u.EulaAccepted) { $u.AcceptEula() }
            $null = $toInstall.Add($u)
            Write-Log "Found: $($u.Title)"
        }
    }

    if ($toInstall.Count -eq 0) {
        Write-Log "KB$KB isn't offered to this device. It may be superseded by a newer update or already installed; check Windows Update."
        exit 3
    }

    Write-Log 'Downloading ...'
    $downloader = $session.CreateUpdateDownloader()
    $downloader.Updates = $toInstall
    $dl = $downloader.Download()
    Write-Log ("Download result: {0} (0x{1:X8})" -f $resultNames[[int]$dl.ResultCode], $dl.HResult)
    if ($dl.ResultCode -notin 2, 3) { exit 4 }

    Write-Log 'Installing (this can take 20-40 minutes) ...'
    $installer = $session.CreateUpdateInstaller()
    $installer.Updates = $toInstall
    $inst = $installer.Install()
    Write-Log ("Install result: {0} (0x{1:X8}). Restart required: {2}" -f $resultNames[[int]$inst.ResultCode], $inst.HResult, $inst.RebootRequired)

    if ($inst.ResultCode -notin 2, 3) {
        Write-Log 'Install failed after the repair. If the error is still 0x80240035 / 0x800f081f, do the in-place reinstall.'
        exit 4
    }
    if ($inst.RebootRequired) {
        Write-Log 'Update installed. Restart the device to finish (this script does not restart it).'
    }
    exit 0
}
catch {
    Write-Log ("Windows Update error: {0} (0x{1:X8})" -f $_.Exception.Message, $_.Exception.HResult)
    exit 4
}
