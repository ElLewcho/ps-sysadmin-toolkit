<#
.SYNOPSIS
    Silently installs an HP SoftPaq (driver/firmware package) by number. Built for NinjaOne.

.DESCRIPTION
    Downloads spXXXXXX.exe from HP, checks it's signed by HP Inc., unpacks it, and runs
    the silent install command HP defines in the SoftPaq's .cva file (falls back to /s).

    NinjaOne script variables (Administration > Library > Automation > edit script >
    Script Variables). NinjaOne passes them to the script as environment variables:

      Name (as typed in NinjaOne)  Type       Env var              Example / default
      ---------------------------  ---------  -------------------  ---------------------------
      SoftPaq Number               String     $env:softpaqNumber   173792  (required)
      Download URL                 String     $env:downloadUrl     optional; overrides HP's FTP path
      Restart After Install        Checkbox   $env:restartAfterInstall  off
      Custom Field                 String     $env:customField     optional; text custom field to
                                                                   write the result to, e.g. hpDriverStatus

    The same values can also be passed as normal parameters when run by hand:
      .\Install-HPSoftPaq.ps1 -SoftPaqNumber 173792

    Run as System.

    Exit codes: 0 installed (3010 = installed, restart needed), 1 bad parameters,
    2 download failed, 3 signature check failed, 4 unpack failed, other = installer's own code.
#>
[CmdletBinding()]
param(
    [string]$SoftPaqNumber = $env:softpaqNumber,
    [string]$DownloadUrl   = $env:downloadUrl,
    [string]$RestartAfterInstall = $env:restartAfterInstall,
    [string]$CustomField   = $env:customField
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

function Write-Result {
    param([int]$Code, [string]$Message)
    Write-Output $Message
    if ($CustomField -and (Get-Command Ninja-Property-Set -ErrorAction SilentlyContinue)) {
        try { Ninja-Property-Set $CustomField ("{0:yyyy-MM-dd HH:mm} SP{1}: {2}" -f (Get-Date), $num, $Message) }
        catch { Write-Output "Couldn't write custom field '$CustomField': $($_.Exception.Message)" }
    }
    exit $Code
}

# --- Parameters ---------------------------------------------------------------------
$num = ($SoftPaqNumber -replace '^\s*sp', '' -replace '\.exe\s*$', '').Trim()
if ($num -notmatch '^\d{4,7}$') { Write-Result 1 "SoftPaq Number must be digits like 173792 (got '$SoftPaqNumber')." }
$restart = $RestartAfterInstall -match '^(true|1|yes)$'

if (-not $DownloadUrl) {
    # HP's FTP folders cover 500 SoftPaqs each: sp173501-174000 holds sp173792.
    $low  = [math]::Floor(([int]$num - 1) / 500) * 500 + 1
    $DownloadUrl = "https://ftp.hp.com/pub/softpaq/sp$low-$($low + 499)/sp$num.exe"
}
if ($DownloadUrl -notmatch '^https://') { Write-Result 1 "Download URL must be HTTPS (got '$DownloadUrl')." }

$work = Join-Path $env:ProgramData 'HPSoftPaq'
$exe  = Join-Path $work "sp$num.exe"
$dest = "C:\SWSetup\SP$num"
$null = New-Item -ItemType Directory -Path $work -Force

$model = (Get-CimInstance Win32_ComputerSystem).Model
Write-Output "Device: $env:COMPUTERNAME ($model). SoftPaq: sp$num"

# --- Download -----------------------------------------------------------------------
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    Write-Output "Downloading $DownloadUrl"
    Invoke-WebRequest -Uri $DownloadUrl -OutFile $exe -UseBasicParsing
    Write-Output ("Downloaded {0:N1} MB" -f ((Get-Item $exe).Length / 1MB))
} catch {
    Write-Result 2 "Download failed: $($_.Exception.Message)"
}

# --- Check it's really from HP ------------------------------------------------------
$sig = Get-AuthenticodeSignature -FilePath $exe
if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'O=HP Inc') {
    Remove-Item $exe -Force -ErrorAction SilentlyContinue
    Write-Result 3 "Signature check failed (status $($sig.Status), signer $($sig.SignerCertificate.Subject)). File deleted."
}
Write-Output 'Signed by HP Inc.'

# --- Unpack, then run HP's own silent install command --------------------------------
try {
    if (Test-Path $dest) { Remove-Item $dest -Recurse -Force }
    $p = Start-Process -FilePath $exe -ArgumentList '/s', '/e', '/f', "`"$dest`"" -Wait -PassThru
    if (-not (Test-Path $dest)) { throw "nothing was unpacked (exit code $($p.ExitCode))" }
} catch {
    Write-Result 4 "Unpack failed: $($_.Exception.Message)"
}

$cva = Get-ChildItem -Path $dest -Filter *.cva -File -ErrorAction SilentlyContinue | Select-Object -First 1
$silent = $null
if ($cva) {
    $line = Get-Content $cva.FullName | Where-Object { $_ -match '^\s*SilentInstall\s*=' } | Select-Object -First 1
    if ($line) { $silent = ($line -replace '^\s*SilentInstall\s*=\s*', '').Trim() }
}

if ($silent) {
    Write-Output "Running HP's silent install command: $silent"
    $p = Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', $silent -WorkingDirectory $dest -Wait -PassThru -WindowStyle Hidden
} else {
    Write-Output 'No SilentInstall command in the .cva; using the SoftPaq''s own /s.'
    $p = Start-Process -FilePath $exe -ArgumentList '/s', '/f', "`"$dest`"" -Wait -PassThru
}
$code = $p.ExitCode
Remove-Item $exe -Force -ErrorAction SilentlyContinue

# --- Result -------------------------------------------------------------------------
if ($code -in 0, 3010, 1641) {
    $needsRestart = $code -ne 0
    if ($restart) {
        Write-Output 'Restarting in 5 minutes (Restart After Install is ticked).'
        & shutdown.exe /r /t 300 /d p:2:4 /c 'IT maintenance: this PC will restart in 5 minutes to finish a driver update. Please save your work.'
        Write-Result 0 "Installed. Restart scheduled."
    }
    if ($needsRestart) { Write-Result 3010 'Installed. Restart needed to finish.' }
    Write-Result 0 'Installed.'
}
Write-Result $code "Installer failed with exit code $code. Files left in $dest for checking."
