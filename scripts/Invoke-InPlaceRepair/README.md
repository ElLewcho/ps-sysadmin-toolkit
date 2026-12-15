# Invoke-InPlaceRepair

A PowerShell script that silently repairs Windows 11 devices whose cumulative updates keep failing because of component store corruption, by running an **in-place upgrade that keeps apps, files and settings**. Built for running across a fleet from an RMM tool (NinjaOne, Intune, PDQ and so on) as SYSTEM.

## The problem it fixes

The update fails over and over, usually with one of these codes:

| Where you see it | Code |
|---|---|
| RMM / Windows Update history | `0x80240035` (WU_E_UPDATE_NOT_PROCESSED) or `0x80240022` |
| Event Viewer > Windows Logs > **Setup** (event ID 3) | `Package KBxxxxxxx failed to be changed to the Staged state. Status: 0x800f081f` |
| `C:\Windows\Logs\CBS\CBS.log` | `Could not find <component>, version 10.0.xxxxx.1 ... 800f081f` and `Attempting to mark store corrupt with category 'CorruptManifest'` |

Cumulative updates are built as differences against the original (RTM) versions of Windows components. If those originals are missing from `C:\Windows\WinSxS`, Windows can't build the new files, and every cumulative update fails at the staging step.

Try `DISM /Online /Cleanup-Image /RestoreHealth` first ([Repair-ComponentStore](../Repair-ComponentStore/) does this and retries the update). If it doesn't fix it (Windows Update can't always supply the missing originals), an in-place upgrade from install media rebuilds the component store. This script does that silently, at scale, with safety checks.

## What it does

1. **Skips devices it shouldn't touch:** already patched (`-MinUBR`), or no `0x800f081f` staging failures in the Setup log in the last 30 days (override with `-Force`).
2. **Checks the basics:** admin/SYSTEM, at least 30 GB free, on mains power, and whether a restart is pending.
3. **Picks the right ISO** for the language Windows was originally installed in. "Keep apps and files" only works when the ISO language matches.
4. **Downloads or copies the ISO** (HTTPS or UNC), with progress every 15 seconds. Catches expired Microsoft download links before it starts.
5. **Checks the ISO matches** the device's edition, build and language before running setup.
6. **Runs `setup.exe /auto upgrade /quiet`**, with progress every 30 seconds (setup's percentage plus the latest line of `setupact.log`).
7. **Deletes the ISO** after success. If setup fails, the ISO is kept so a re-run doesn't download it again.
8. **Never restarts** unless you pass `-Reboot`.

## Requirements

- Windows 11 (also works on Windows 10 with Windows 10 media)
- Windows PowerShell 5.1, run as administrator or SYSTEM
- A Windows ISO that matches the devices:
  - **The same build or newer:** for example, 26100 media for 24H2 devices.
  - **The same base language:** check `HKLM\SYSTEM\CurrentControlSet\Control\Nls\Language\InstallLanguage`. `0409` is en-US, `0809` is en-GB.
  - **An edition matching the device:** the standard multi-edition ISO covers Home, Pro and Education.

You can download ISOs from [Microsoft's Windows 11 download page](https://www.microsoft.com/software-download/windows11). Those links expire after 24 hours, so for a rollout that takes longer, host the ISO yourself (file share, Azure blob, SharePoint direct link) and point the script at that.

## Usage

Check which devices qualify, without changing anything:

```powershell
.\Invoke-InPlaceRepair.ps1 -IsoSource '\\server\share\Win11_en-us.iso' -CheckOnly
```

One ISO for all devices:

```powershell
.\Invoke-InPlaceRepair.ps1 -IsoSource 'https://example.com/Win11_en-us.iso'
```

Different ISOs per base language (hashtable):

```powershell
.\Invoke-InPlaceRepair.ps1 -IsoByLanguage @{
    'en-US' = 'https://example.com/Win11_en-us.iso'
    'en-GB' = 'https://example.com/Win11_en-gb.iso'
}
```

Same thing as a single string, for RMM tools that only pass text parameters:

```powershell
.\Invoke-InPlaceRepair.ps1 -IsoByLanguage "en-US=https://example.com/Win11_en-us.iso|en-GB=https://example.com/Win11_en-gb.iso"
```

Skip devices already on the update that was failing (e.g. build 26100.4351), and let setup restart the device when it's ready:

```powershell
.\Invoke-InPlaceRepair.ps1 -IsoSource '\\server\share\Win11_en-us.iso' -MinUBR 4351 -Reboot
```

### Parameters

| Parameter | Description |
|---|---|
| `-IsoSource` | One ISO (UNC path or HTTPS URL) for every device. |
| `-IsoByLanguage` | One ISO per base language, as a hashtable or `"lang=source\|lang=source"`. |
| `-MinUBR` | Skip devices at or above this update build revision. `0` (default) = don't skip. |
| `-CheckOnly` | Report whether the device qualifies. Downloads nothing, installs nothing. |
| `-Force` | Run even if no `0x800f081f` staging failures are found. |
| `-Reboot` | Let setup restart the device automatically. |

### Exit codes

| Code | Meaning |
|---|---|
| 0 | Setup staged successfully. Restart to finish (automatic with `-Reboot`). |
| 10 | Skipped: already patched (`-MinUBR`). |
| 11 | Skipped: no `0x800f081f` staging failures found (use `-Force` to override). |
| 12 | `-CheckOnly`: device qualifies, nothing done. |
| 20 | Not running as administrator/SYSTEM. |
| 21 | Less than 30 GB free. |
| 22 | On battery. |
| 23 | ISO download/copy failed, or the download link has expired. |
| 24 | ISO doesn't match the device (build, edition or language). |
| 25 | Setup reported an error (see logs). |
| 26 | No ISO configured for the device's base language. |

### Logs

- Script log: `C:\ProgramData\ComponentStoreRepair\InPlaceRepair-<timestamp>.log`
- Setup logs (copied on failure): `C:\ProgramData\ComponentStoreRepair\SetupLogs`
- Live setup log: `C:\$WINDOWS.~BT\Sources\Panther\setupact.log`

## Rollout tips

- **Pilot first.** Run `-CheckOnly` everywhere, then the real thing on 2–3 devices. Restart them and confirm the update installs before doing the rest.
- **Restart devices before running.** A pending restart can stop setup from starting.
- **Set a long timeout.** Allow at least 2.5 hours in your RMM: the download plus setup's first phase run inside the script.
- **Stagger the runs.** Each device downloads an 8–9 GB ISO, so don't run them all at once.
- **Expect a long restart.** After the restart, the device shows "Working on updates" for 30–60 minutes with several restarts. Warn users or schedule it out of hours.
- **BITS in an elevated console.** BITS can fail with `0x800704DD`. The script falls back to a direct download automatically, and BITS works normally under SYSTEM.
- **Windows.old.** After the upgrade, `C:\Windows.old` (20–30 GB) is kept for 10 days for rollback, then removed automatically.

## Disclaimer

Provided as-is, without warranty. An in-place upgrade is a supported Windows repair method that keeps apps, files and settings, but test on your own devices and make sure you have backups before running it across a fleet.
