# Install-DellUpdate

Silently installs a Dell Update Package (a driver, BIOS or firmware `.exe` from dell.com/support). The Dell counterpart of [Install-HPSoftPaq](../Install-HPSoftPaq/). Built for NinjaOne, but runs fine by hand.

It downloads the package, checks it's signed by Dell, and runs it with `/s`, logging to `C:\ProgramData\DellUpdate\<package>.log`. If the update needs a restart and BitLocker is on, it suspends BitLocker for that one restart, so a BIOS or firmware update doesn't trigger a recovery key prompt.

## Getting the link

On the driver's page on dell.com/support, right-click **Download** and choose **Copy link**. It looks like `https://dl.dell.com/FOLDER.../1/Name_Version.EXE`.

## NinjaOne

Add it in **Administration > Library > Automation** as a PowerShell script, **Run As: System**, with these script variables:

| Variable | Type | What it does |
|---|---|---|
| Download URL | String/Text | Required. The link to the Dell `.exe` |
| Restart After Install | Checkbox | Restart 5 minutes after an install that needs it, with a warning to the user |

## By hand

```powershell
.\Install-DellUpdate.ps1 -DownloadUrl 'https://dl.dell.com/FOLDER.../1/Name.EXE'
```

Run it from an elevated PowerShell.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | Installed, or already up to date |
| 3010 | Installed, restart needed |
| 1 | Bad parameters, not elevated, or the package failed (see its log) |
| 2 | Download failed |
| 3 | Signature check failed (file deleted) |
| 4 | A prerequisite is missing (e.g. an older BIOS must be installed first) |
| 5 | Not for this device (wrong model, OS or hardware) |
| 7 | A BIOS password is set and the update needs it |
| 8 | Downgrade not allowed |
| other | The package's own exit code |

## Notes

- Dell packages check the model themselves, so pushing one to the wrong model fails safely with exit 5.
- For keeping whole fleets up to date, Dell Command | Update (`dcu-cli.exe /applyUpdates`) picks the right drivers per model automatically. This script is for pushing one specific package.
