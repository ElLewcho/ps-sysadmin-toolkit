<#
.SYNOPSIS
    Shows a message on the Windows sign-in screen. Cleared automatically at the next restart.

.DESCRIPTION
    Sets the sign-in notice (the box users click OK on before signing in). By default a
    SYSTEM task clears it at the next start and puts back whatever notice was there before.

    NinjaOne script variables:
      Title              String/Text   heading of the notice (optional)
      Message            String/Text   the notice text (required unless Clear)
      Keep After Reboot  Checkbox      don't clear it at the next restart
      Clear              Checkbox      remove the notice now (Title and Message are ignored)

    By hand:
      .\Set-LoginBanner.ps1 -Title 'LAB MACHINE NOTICE' -Message 'Please restart this PC today.'
      .\Set-LoginBanner.ps1 -Clear

    Run as administrator or System.

    Exit codes: 0 done, 1 not elevated, 2 failed, 3 no Message given.

.NOTES
    - The task runs at start-up. A "Shut down" with Fast Startup on isn't a real start, so
      the notice stays until the next Restart.
    - If a Group Policy sets a sign-in notice, it will overwrite this one at the next refresh.
#>
[CmdletBinding()]
param(
    [string]$Title,
    [string]$Message,
    [switch]$KeepAfterReboot,
    [switch]$Clear
)

$ErrorActionPreference = 'Stop'

# NinjaOne passes script variables as environment variables; typed parameters win.
function Test-Box([string]$Value) { "$Value".Trim() -match '^(true|1|yes)$' }
if (-not $Title)   { $Title   = "$env:title".Trim() }
if (-not $Message) { $Message = "$env:message".Trim() }
if (-not $KeepAfterReboot -and (Test-Box $env:keepAfterReboot)) { $KeepAfterReboot = [switch]$true }
if (-not $Clear -and (Test-Box $env:clear)) { $Clear = [switch]$true }
if (-not $Message -and -not $Clear) { Write-Output 'Give a Message (the Title is optional).'; exit 3 }

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Output 'Run as administrator or System.'; exit 1 }

$policy   = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
$backup   = 'HKLM:\SOFTWARE\LoginBanner'   # the notice that was there before (admin-only key)
$taskName = 'ClearLoginBanner'

# Puts back the previous notice (or none) and removes the task. Used by -Clear and by the
# start-up task, which runs it as an encoded command so there's no script file to tamper with.
$clearCode = @'
$policy = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
$backup = 'HKLM:\SOFTWARE\LoginBanner'
$old = Get-ItemProperty -Path $backup -ErrorAction SilentlyContinue
Set-ItemProperty -Path $policy -Name legalnoticecaption -Value $(if ($old) { [string]$old.Caption } else { '' })
Set-ItemProperty -Path $policy -Name legalnoticetext    -Value $(if ($old) { [string]$old.Text } else { '' })
Remove-Item -Path $backup -Force -ErrorAction SilentlyContinue
Unregister-ScheduledTask -TaskName 'ClearLoginBanner' -Confirm:$false -ErrorAction SilentlyContinue
'@

try {
    # Tidy up the older version of this script if it was used on this PC.
    Unregister-ScheduledTask -TaskName 'ClearLabLoginBanner' -Confirm:$false -ErrorAction SilentlyContinue
    Remove-Item -Path "$env:ProgramData\ClearLabLoginBanner.ps1" -Force -ErrorAction SilentlyContinue

    if ($Clear) {
        & ([scriptblock]::Create($clearCode))
        Write-Output 'Sign-in notice removed (any previous notice restored).'
        exit 0
    }

    # Save the existing notice once, so running this again doesn't save our own banner.
    if (-not (Test-Path $backup)) {
        $cur = Get-ItemProperty -Path $policy -ErrorAction SilentlyContinue
        $null = New-Item -Path $backup -Force
        $null = New-ItemProperty -Path $backup -Name Caption -Value ([string]$cur.legalnoticecaption) -PropertyType String -Force
        $null = New-ItemProperty -Path $backup -Name Text    -Value ([string]$cur.legalnoticetext)    -PropertyType String -Force
    }

    Set-ItemProperty -Path $policy -Name legalnoticecaption -Value $Title
    Set-ItemProperty -Path $policy -Name legalnoticetext    -Value $Message

    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
    if ($KeepAfterReboot) {
        Write-Output "Sign-in notice set: '$Title'. It stays until you run this with Clear."
        exit 0
    }

    $encoded   = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($clearCode))
    $action    = New-ScheduledTaskAction -Execute "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe" -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encoded"
    $trigger   = New-ScheduledTaskTrigger -AtStartup
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings `
        -Description 'Removes the temporary sign-in notice (Set-LoginBanner), then deletes itself.' -Force | Out-Null

    Write-Output "Sign-in notice set: '$Title'. It will be removed at the next restart."
    exit 0
} catch {
    Write-Output "Failed: $($_.Exception.Message)"
    exit 2
}
