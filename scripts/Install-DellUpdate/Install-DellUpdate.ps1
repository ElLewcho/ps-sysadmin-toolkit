<#
.SYNOPSIS
    Silently installs a Dell Update Package (driver, BIOS or firmware .exe). Built for NinjaOne.

.DESCRIPTION
    Downloads the package from Dell, checks it's signed by Dell, and runs it with /s
    (silent), logging to C:\ProgramData\DellUpdate.

    Get the link from the driver's page on dell.com/support: right-click Download >
    Copy link. It looks like https://dl.dell.com/FOLDER.../1/Name_Version.EXE

    NinjaOne script variables (passed to the script as environment variables):
      Download URL           String/Text   required
      Restart After Install  Checkbox      restart 5 minutes after an install that needs it

    By hand:
      .\Install-DellUpdate.ps1 -DownloadUrl 'https://dl.dell.com/FOLDER.../1/Name.EXE'

    Run as System.

    If an update needs a restart and BitLocker is on, BitLocker is suspended for one
    restart so a BIOS or firmware update doesn't trigger a recovery key prompt.

    Exit codes:
      0     installed, or already up to date
      3010  installed, restart needed
      1     bad parameters / not elevated
      2     download failed
      3     signature check failed
      5     not for this device (Dell exit 5: wrong model, OS or hardware)
      4     prerequisite missing (Dell exit 4)
      7     BIOS password set; the update needs it (Dell exit 7)
      8     downgrade not allowed (Dell exit 8)
      other the package's own code (see its log)
#>
[CmdletBinding()]
param(
    [string]$DownloadUrl = $env:downloadUrl,
    [string]$RestartAfterInstall = $env:restartAfterInstall
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'


# --- Parameters ---------------------------------------------------------------------
$DownloadUrl = "$DownloadUrl".Trim()
if (-not $DownloadUrl) { Write-Output 'Give the Download URL (copy it from the driver page on dell.com/support).'; exit 1 }
if ($DownloadUrl -notmatch '^https://([^/]+\.)?dell\.com/[^?]+\.exe(\?.*)?$') {
    Write-Output "Download URL must be an HTTPS link to a .exe on dell.com (got '$DownloadUrl')."; exit 1
}
$restart = "$RestartAfterInstall".Trim() -match '^(true|1|yes)$'

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Output 'Run as administrator or System.'; exit 1 }

$name = (($DownloadUrl -split '\?')[0] -split '/')[-1]
$work = Join-Path $env:ProgramData 'DellUpdate'
$exe  = Join-Path $work $name
$log  = Join-Path $work ([IO.Path]::GetFileNameWithoutExtension($name) + '.log')
$null = New-Item -ItemType Directory -Path $work -Force

$cs = Get-CimInstance Win32_ComputerSystem
Write-Output "Device: $env:COMPUTERNAME ($($cs.Manufacturer) $($cs.Model)). Package: $name"
if ($cs.Manufacturer -notmatch 'Dell') { Write-Output 'Note: this is not a Dell device; the package will most likely refuse to install (exit 5).' }

# --- Download -----------------------------------------------------------------------
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    Write-Output "Downloading $DownloadUrl"
    # Dell's download servers often refuse PowerShell's default user agent.
    Invoke-WebRequest -Uri $DownloadUrl -OutFile $exe -UseBasicParsing `
        -UserAgent 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36'
    Write-Output ("Downloaded {0:N1} MB" -f ((Get-Item $exe).Length / 1MB))
} catch {
    Write-Output "Download failed: $($_.Exception.Message)"; exit 2
}

# --- Check it's really from Dell ----------------------------------------------------
$sig = Get-AuthenticodeSignature -FilePath $exe
if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'O="?Dell') {
    Remove-Item $exe -Force -ErrorAction SilentlyContinue
    Write-Output "Signature check failed (status $($sig.Status), signer $($sig.SignerCertificate.Subject)). File deleted."; exit 3
}
Write-Output "Signed by $(($sig.SignerCertificate.Subject -split ',')[0] -replace '^CN=', '')."

# --- Install ------------------------------------------------------------------------
Write-Output "Installing silently. Log: $log"
$p = Start-Process -FilePath $exe -ArgumentList '/s', "/l=`"$log`"" -Wait -PassThru
$code = $p.ExitCode
Remove-Item $exe -Force -ErrorAction SilentlyContinue

# --- Result (Dell Update Package exit codes) -----------------------------------------
switch ($code) {
    0 { Write-Output 'Installed.'; exit 0 }
    3 { Write-Output 'Already up to date (this version or newer is installed).'; exit 0 }
    2 {
        # A BIOS/firmware update flashes during the restart: suspend BitLocker for that one restart.
        try {
            $bl = Get-BitLockerVolume -MountPoint $env:SystemDrive -ErrorAction Stop
            if ($bl.ProtectionStatus -eq 'On') {
                Suspend-BitLocker -MountPoint $env:SystemDrive -RebootCount 1 | Out-Null
                Write-Output 'BitLocker suspended for the next restart.'
            }
        } catch { Write-Output "Couldn't check BitLocker: $($_.Exception.Message)" }

        if ($restart) {
            & shutdown.exe /r /t 300 /d p:2:4 /c 'IT maintenance: this PC will restart in 5 minutes to finish a Dell update. Please save your work and keep it plugged in.'
            Write-Output 'Installed. Restarting in 5 minutes (Restart After Install is ticked).'; exit 0
        }
        Write-Output 'Installed. Restart needed to finish.'; exit 3010
    }
    1 { Write-Output "Install failed (Dell exit 1). See $log."; exit 1 }
    4 { Write-Output "A prerequisite is missing (Dell exit 4), e.g. an older BIOS or driver must be installed first. See $log."; exit 4 }
    5 { Write-Output "This package isn't for this device (Dell exit 5: wrong model, OS or hardware). See $log."; exit 5 }
    6 { Write-Output 'Installed; the package is restarting the device itself.'; exit 0 }
    7 { Write-Output "A BIOS password is set and the update needs it (Dell exit 7). See $log."; exit 7 }
    8 { Write-Output "Downgrade not allowed: a newer version is installed (Dell exit 8)."; exit 8 }
    default { Write-Output "Install failed with exit code $code. See $log."; exit $code }
}
