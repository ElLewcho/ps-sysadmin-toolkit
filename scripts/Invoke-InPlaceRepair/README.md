# Invoke-InPlaceRepair

A PowerShell script that silently repairs Windows 11 devices whose cumulative updates keep failing because of component store corruption, by running an **in-place upgrade that keeps apps, files and settings**. It's built for running across a fleet from an RMM tool (NinjaOne, Intune, PDQ and so on) as SYSTEM, with safety checks so it only touches devices that need it, and only with media that matches the device.

## The problem it fixes

The update fails over and over:

| Where you see it | Code |
|---|---|
| RMM / Windows Update history | `0x80240035` (WU_E_UPDATE_NOT_PROCESSED) or `0x80240022` |
| Event Viewer > Windows Logs > **Setup** (event ID 3) | `Package KBxxxxxxx failed to be changed to the Staged state. Status: 0x800f081f` |
| `C:\Windows\Logs\CBS\CBS.log` | `Could not find <component>, version 10.0.xxxxx.1 ... 800f081f` and `Attempting to mark store corrupt with category 'CorruptManifest'` |

Cumulative updates are built as differences against the original (RTM) versions of Windows components. If those originals are missing from `C:\Windows\WinSxS`, Windows can't build the new files, and every cumulative update fails at the staging step.

Try `DISM /Online /Cleanup-Image /RestoreHealth` first: [Repair-ComponentStore](../Repair-ComponentStore/) does this and retries the update. If that doesn't fix it (Windows Update can't always supply the missing originals), an in-place upgrade from matching install media rebuilds the component store. This script does that silently and at scale.

### Which error triggers the repair

The script decides from the **`0x800f081f` staging failure in the Setup event log**, because that's the actual component store problem this fixes. `0x80240035` and `0x80240022` are generic Windows Update results with several possible causes, so the script logs how many it finds for information, but they don't trigger a three-hour reinstall on their own. Use `-Force` to run on a device regardless.

## Modes

| Mode | What it does |
|---|---|
| `-CheckOnly` | Reports whether the device qualifies and the ISO settings are valid. Downloads nothing, changes nothing. |
| `-CompatScanOnly` | Downloads and verifies the ISO, then runs setup's compatibility scan (`/compat scanonly`). The verified ISO stays cached for the real run. |
| *(default)* | Downloads and verifies the ISO, then runs the silent in-place upgrade. |
| `-Verify` | Run **after the restart**: confirms the upgrade completed (or tells you it rolled back), lifts the Windows Update pause, the target build was reached, there are no new `0x800f081f` failures, the component store is healthy, the domain trust works, no Windows Setup entries are left in the boot menu, and BitLocker is back on. |
| `-RepairBootMenu` | Removes Windows Setup entries left in the boot menu by a failed or interrupted attempt, and makes the running Windows the default again. Backs up the boot configuration first. See [If a device gets stuck in WinRE](#if-a-device-gets-stuck-in-winre-windows-rollback-loop). |

## Safety checks

Before setup runs, the script checks all of the following:

- **One run at a time.** A system-wide lock means a second run exits straight away (also if Windows Setup is already running, or a repair is staged and waiting for its restart).
- **Clean boot menu.** It refuses to run while Windows Setup entries from an earlier attempt are still in the boot menu.
- **Needs the repair.** It skips devices already at `-MinVersion` and devices without `0x800f081f` staging failures (unless `-Force`).
- **No pending restart.** It skips the device until it has restarted (unless `-IgnorePendingRestart`).
- **Secure source.** Only HTTPS URLs or UNC paths are accepted; plain HTTP is refused, including HTTPS links that redirect to HTTP.
- **Verified ISO.** The ISO's SHA-256 must match `-IsoSha256`, checked after downloading and again before reusing a cached copy. `setup.exe` on the ISO must carry a valid Microsoft signature.
- **Matching media.** The ISO's build, edition, architecture (x64/ARM64) and base language must match the device. A **newer build** is refused unless you pass `-AllowFeatureUpgrade`, because that's a feature upgrade, not a repair. A newer update revision on the same build is fine.
- **Hard timeouts.** The download (default 120 min) and setup (default 240 min) are stopped cleanly if they run over. Stopping setup before the restart is safe, since nothing has been applied to the running Windows yet.
- **No surprise restarts.** It never restarts the device unless you pass `-Reboot`.

## How setup is run

These are lessons from a test device that got stuck in a WinRE "Windows Rollback" loop:

- **From a folder, not the mounted ISO.** The script copies the ISO's contents to `C:\ProgramData\ComponentStoreRepair\Media` and runs setup from there. With an ISO mounted (it counts as a DVD), BitLocker refused to reseal to the TPM during setup (`0x80310030`, bootable media detected). The folder is deleted once setup finishes.
- **BitLocker suspended first.** The script suspends BitLocker for 3 restarts before setup runs, rather than relying on setup to do it, and resumes it straight away if setup fails. It resumes on its own after the third restart; `-Verify` checks it's back on.
- **Windows Update paused.** On the same test device, Windows Update started its own setup run (`/Product Client /Install`) a few hours after the repair had staged. That replaced the staged repair, since there's only one `C:\$WINDOWS.~BT`, and the user's restart then interrupted it, so it rolled back. The script now pauses Windows Update (`-PauseUpdatesDays`, default 2) before setup runs. `-Verify`, or a failed run, puts the previous pause settings back. Policies that manage Windows Update (WSUS, Windows Update for Business, RMM patching) can override the pause, so **exclude the device from RMM patching during the repair** too.
- **The check after the restart runs by itself.** Once setup has staged, the script copies itself to `C:\ProgramData\ComponentStoreRepair`, locks that folder down to SYSTEM and Administrators, and registers a SYSTEM scheduled task, `InPlaceRepair-Verify`. That task runs `-Verify -FixBootMenu` 10 minutes after Windows next starts, then deletes itself. If the repair rolled back, the task also removes setup's leftover boot entries, so the device can't get stuck in WinRE. Turn this off with `-NoAutoVerify`.
- **Results in your RMM.** Pass `-CustomField <name>` to write each result (exit code and message) to a NinjaOne text custom field through `ninjarmm-cli`, including the result of the check after the restart. Give the field **Automation: Write** access.
- **The script restarts the device, not the user.** With `-Reboot`, it schedules a forced restart after a warning (`-RebootDelayMinutes`, default 10). Without `-Reboot`, users must choose **Restart**, not Shut down, and click **Restart anyway** if apps block it. Otherwise the repair can be interrupted and BitLocker stays suspended until they do.
- **64-bit only.** If a 32-bit RMM agent starts it, the script relaunches itself in 64-bit PowerShell.

## Requirements

- Windows 11 (also works on Windows 10 with Windows 10 media)
- Windows PowerShell 5.1, run as administrator or SYSTEM
- A Windows ISO that matches the devices:
  - **The same build:** for example, 26100 media for 24H2 devices.
  - **The same base language:** check `HKLM\SYSTEM\CurrentControlSet\Control\Nls\Language\InstallLanguage`. `0409` is en-US, `0809` is en-GB.
  - **The same architecture and an edition matching the device:** the standard multi-edition ISO covers Home, Pro and Education.
- The ISO's **SHA-256 hash.** Microsoft lists it on the [Windows 11 download page](https://www.microsoft.com/software-download/windows11) under "Verify your download", or calculate it with `Get-FileHash` from a copy you trust.

Microsoft's download links expire after 24 hours. For a rollout that takes longer, host the ISO yourself (file share, Azure blob, SharePoint direct link) and point the script at that.

## Usage

**1. Check which devices qualify** (changes nothing):

```powershell
.\Invoke-InPlaceRepair.ps1 -IsoSource '\\server\share\Win11_en-us.iso' -IsoSha256 '<sha256>' -MinVersion 26100.4351 -CheckOnly
```

**2. Optionally, run a compatibility scan** (downloads and caches the verified ISO):

```powershell
.\Invoke-InPlaceRepair.ps1 -IsoSource '\\server\share\Win11_en-us.iso' -IsoSha256 '<sha256>' -CompatScanOnly
```

**3. Run the repair.** For a fully hands-off run, add `-Reboot`, and add `-CustomField` to see the results in NinjaOne:

```powershell
.\Invoke-InPlaceRepair.ps1 -IsoSource '\\server\share\Win11_en-us.iso' -IsoSha256 '<sha256>' -MinVersion 26100.4351 -Reboot -CustomField inPlaceRepairStatus
```

**4. After the restart, check it worked.** This runs by itself (the `InPlaceRepair-Verify` task), but you can also run it by hand:

```powershell
.\Invoke-InPlaceRepair.ps1 -Verify -MinVersion 26100.4351
```

**Different ISOs per base language** (hashtable):

```powershell
.\Invoke-InPlaceRepair.ps1 `
    -IsoByLanguage @{ 'en-US' = 'https://example.com/Win11_en-us.iso'; 'en-GB' = 'https://example.com/Win11_en-gb.iso' } `
    -IsoSha256     @{ 'en-US' = '<sha256 of en-us iso>';              'en-GB' = '<sha256 of en-gb iso>' }
```

The same thing as single strings, for RMM tools that only pass text parameters:

```powershell
.\Invoke-InPlaceRepair.ps1 -IsoByLanguage "en-US=https://example.com/Win11_en-us.iso|en-GB=https://example.com/Win11_en-gb.iso" -IsoSha256 "en-US=<hash>|en-GB=<hash>"
```

### Running it from NinjaOne

The script reads NinjaOne **script variables**, so you don't have to type parameters. In **Administration > Library > Automation**, add it as a PowerShell script, set **Run As: System**, and give it a **timeout of at least 5 hours**. Then add these script variables. NinjaOne turns each name into an environment variable; check that the calculated name it shows matches the third column.

| Variable name | Type | Calculated name | What it does |
|---|---|---|---|
| ISO En US | String/Text | `isoEnUs` | Link or UNC path to the en-US ISO |
| ISO En GB | String/Text | `isoEnGb` | Link or UNC path to the en-GB ISO |
| ISO SHA256 En US | String/Text | `isoSha256EnUs` | Optional: SHA-256 of the en-US ISO |
| ISO SHA256 En GB | String/Text | `isoSha256EnGb` | Optional: SHA-256 of the en-GB ISO |
| Skip Hash Check | Checkbox | `skipHashCheck` | Tick if you have no hashes |
| Min Version | String/Text | `minVersion` | Optional: target build, e.g. `26300.10251` |
| Mode | Dropdown | `mode` | `Repair` (default), `Check only`, `Compat scan only`, `Verify`, `Repair boot menu` |
| Reboot | Checkbox | `reboot` | Tick for a hands-off run (restart after staging) |
| Reboot Delay Minutes | Integer | `rebootDelayMinutes` | Warning before the restart; default 10 |
| Force | Checkbox | `force` | Run even without 0x800f081f failures |

Optional extras with the same naming pattern: `pauseUpdatesDays` (Integer), `noAutoVerify` (Checkbox), `isoSource` (String, one ISO for every device), `customField` (String). Anything typed in **Preset Parameter** overrides the variables.

### Parameters

| Parameter | Description |
|---|---|
| `-IsoSource` | One ISO (HTTPS URL or UNC path) for every device. |
| `-IsoByLanguage` | One ISO per base language, as a hashtable or `"lang=source\|lang=source"`. |
| `-IsoSha256` | Expected SHA-256: one hash, or one per language in the same formats. Required unless `-SkipHashCheck`. |
| `-SkipHashCheck` | Don't require a hash. Not recommended; the setup.exe signature is still checked. |
| `-MinVersion` | Target build and revision, e.g. `26100.4351`. Devices at or above it are skipped; `-Verify` checks the device reached it. |
| `-AllowFeatureUpgrade` | Allow an ISO with a newer build than the device. |
| `-IgnorePendingRestart` | Run even if a restart is pending. |
| `-DownloadTimeoutMinutes` | Abort the download after this long. Default 120. |
| `-SetupTimeoutMinutes` | Stop setup after this long. Default 240. |
| `-CheckOnly` / `-CompatScanOnly` / `-Verify` / `-RepairBootMenu` | Modes; see above. Use one at a time. |
| `-Force` | Run even if no `0x800f081f` staging failures are found. |
| `-Reboot` | Restart the device once setup is staged (forced, after a warning). Recommended. |
| `-NoAutoVerify` | Don't register the task that runs `-Verify` after the restart. |
| `-FixBootMenu` | With `-Verify`: remove leftover Windows Setup boot entries if a repair rolled back. The task uses this. |
| `-CustomField` | NinjaOne text custom field to write each result to, e.g. `inPlaceRepairStatus`. |
| `-PauseUpdatesDays` | Pause Windows Update for this many days during the repair (default 2, 0 = don't). `-Verify` lifts it. |
| `-RebootDelayMinutes` | With `-Reboot`, how long to warn the user first. Default 10; 0 restarts straight away. |

### Exit codes

| Code | Meaning |
|---|---|
| 0 | Setup staged. Restart to finish (scheduled automatically with `-Reboot`), then run `-Verify`. |
| 10 | Skipped: already at or above `-MinVersion`. |
| 11 | Skipped: no `0x800f081f` staging failures found (use `-Force` to override). |
| 12 | `-CheckOnly`: device qualifies, nothing done. |
| 13 | `-CompatScanOnly`: no compatibility problems found. |
| 14 | `-Verify`: repair completed and device is healthy. |
| 15 | `-RepairBootMenu`: leftover entries removed, or there were none. |
| 20 | Not running as administrator/SYSTEM. |
| 21 | Less than 40 GB free. |
| 22 | On battery. |
| 23 | ISO download failed, timed out, or the link has expired. |
| 24 | Copying the ISO's contents failed, or the ISO doesn't match the device (build, edition, architecture or language). |
| 25 | Setup or the compatibility scan reported an error (see logs). |
| 26 | No ISO configured for the device's base language. |
| 27 | ISO integrity failure: hash missing or mismatched, or setup.exe signature invalid. |
| 28 | Another repair or Windows Setup is already running, or a repair is staged and waiting for its restart. |
| 29 | A restart is pending: restart and run again, or use `-IgnorePendingRestart`. |
| 30 | Setup timed out and was stopped. Nothing was applied; the ISO is kept for a re-run. |
| 31 | `-Verify`: repair not completed, or the device isn't healthy (see log). |
| 32 | Invalid parameters. |
| 33 | Leftover Windows Setup entries in the boot menu: run `-RepairBootMenu`, restart, then try again. |
| 34 | BitLocker couldn't be suspended. |
| 35 | `-RepairBootMenu` failed, or refused because setup is running or a repair is waiting for its restart. |

### Logs

- Script log: `C:\ProgramData\ComponentStoreRepair\InPlaceRepair-<timestamp>.log`
- Setup logs (copied by setup): `C:\ProgramData\ComponentStoreRepair\SetupLogs`
- Live setup log: `C:\$WINDOWS.~BT\Sources\Panther\setupact.log`

## How long it takes

In testing, the download of an 8–9 GB ISO took 2–10 minutes on a fast connection. **Setup took almost 3 hours before the restart**, with most of that time spent between 90% and 100% while it carries over apps and settings. The restart then takes another 30–60 minutes ("Working on updates", several restarts).

Copying the ISO's contents to a folder adds a few minutes. **Set your RMM script timeout to at least 5 hours.** The script's own timeouts stop things cleanly before the RMM kills the job without logging anything.

## What's kept after the repair

- **Your data and setup:** user files, installed apps, user accounts and settings.
- **Device identity:** domain or Entra join, Group Policy, cached sign-ins, certificates, BitLocker (with the same recovery key), and the RMM agent with its device ID.

Occasionally Windows Hello needs setting up again, some Windows settings (default apps, privacy choices) reset, or optional features need re-enabling. `C:\Windows.old` (20–30 GB) is kept for 10 days so you can roll back from Settings > System > Recovery.

## If a device gets stuck in WinRE ("Windows Rollback" loop)

If the repair fails and the device then starts into **Choose your keyboard layout > Continue to Windows Rollback** over and over, setup's own entries are still the default in the boot menu. The original Windows is normally untouched.

1. At the boot menu (or from WinRE: **Use another operating system**), pick the **Windows 11** entry that starts normally. The other one goes back to WinRE.
2. Once signed in, run `.\Invoke-InPlaceRepair.ps1 -RepairBootMenu` as administrator. It backs up the boot configuration, makes the running Windows the default and deletes setup's entries.
3. Restart and check it starts straight into Windows. Have the BitLocker recovery key to hand.
4. Free the space with Disk Cleanup > **Clean up system files** > **Temporary Windows installation files**.

## Rollout tips

- **Pilot first.** Run `-CheckOnly` everywhere, then the full run on 2–3 devices. Restart them and run `-Verify` before doing the rest.
- **Keep RMM patching away from devices being repaired.** Exclude them from the patch policy until `-Verify` passes, so a patch scan can't wake Windows Update mid-repair.
- **Stagger the runs.** Each device downloads an 8–9 GB ISO, so don't run them all at once.
- **Warn users or schedule out of hours.** The device stays usable while setup runs, but it's slow, and the restart takes up to an hour. Use `-Reboot` so the restart happens straight after staging.
- **Check for BitLocker trouble first.** Devices logging BitLocker event 24641 ("unexpected error ... volume master key during restart") at every start may already have a TPM problem. Pilot on one of those before the rest.
- **BITS in an elevated console.** BITS can fail with `0x800704DD`. The script falls back to a direct download automatically, and BITS works normally under SYSTEM.

## Disclaimer

Provided as-is, without warranty. An in-place upgrade is a supported Windows repair method that keeps apps, files and settings, but test on your own devices and make sure you have backups before running it across a fleet.
