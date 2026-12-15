# Repair-ComponentStore

Repairs the Windows component store with DISM, then (optionally) retries the update that was failing. Try this **first**. If it doesn't fix the problem, use [Invoke-InPlaceRepair](../Invoke-InPlaceRepair/).

## When to use it

Use it when Windows updates keep failing with:

- **In Windows Update or your RMM tool:** `0x80240035` (WU_E_UPDATE_NOT_PROCESSED) or `0x80240022`.
- **In Event Viewer > Windows Logs > Setup (event ID 3):** `Package KBxxxxxxx failed to be changed to the Staged state. Status: 0x800f081f`.

`0x800f081f` means Windows can't find files it needs in its component store (`C:\Windows\WinSxS`). `DISM /RestoreHealth` downloads replacements from Windows Update and often fixes it.

## What it does

1. **Checks the basics:** admin/SYSTEM, free disk space, pending restart. It also starts the update services if they're stopped.
2. **Runs `DISM /ScanHealth`** to record the state before the repair.
3. **Runs `DISM /RestoreHealth`** to repair the store using Windows Update.
4. **Runs `DISM /ScanHealth`** again to confirm the result.
5. **Retries the update:** if `-KB` is given, it searches Windows Update for that KB, then downloads and installs it.
6. **Never restarts the device.** If a restart is needed, the log says so.

## Usage

Run as administrator or SYSTEM, and allow at least **90 minutes**.

Repair, then retry a specific update:

```powershell
.\Repair-ComponentStore.ps1 -KB 5043080
```

Repair only:

```powershell
.\Repair-ComponentStore.ps1
```

| Parameter | Description |
|---|---|
| `-KB` | Optional. The update to retry after the repair, with or without the `KB` prefix. |
| `-SkipUpdate` | Repair only, even if `-KB` is given. |

## Exit codes

| Code | Meaning |
|---|---|
| 0 | Repaired; the update installed or was already present (check the log in case a restart is needed). Or repair-only finished. |
| 1 | Not running as administrator/SYSTEM. |
| 2 | RestoreHealth failed. Use [Invoke-InPlaceRepair](../Invoke-InPlaceRepair/). |
| 3 | Repaired, but Windows Update didn't offer the KB (it may have been replaced by a newer update, or already installed). |
| 4 | Repaired, but the update still failed to download or install. Use [Invoke-InPlaceRepair](../Invoke-InPlaceRepair/). |

## Logs

- Script log: `C:\ProgramData\ComponentStoreRepair\<timestamp>.log`
- DISM: `C:\Windows\Logs\DISM\dism.log`
- Servicing: `C:\Windows\Logs\CBS\CBS.log`

## When RestoreHealth "succeeds" but the update still fails

This is common when the missing files are **original (RTM) versions** of components, often language-pack resources. Windows Update doesn't serve those, so RestoreHealth finishes successfully, the store may even be reported as "repairable" afterwards, and the update still fails with `0x800f081f`. In that case an in-place upgrade from install media is the fix: see [Invoke-InPlaceRepair](../Invoke-InPlaceRepair/).
