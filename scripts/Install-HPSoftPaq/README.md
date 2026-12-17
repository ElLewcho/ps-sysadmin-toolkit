# Install-HPSoftPaq

Silently installs an HP SoftPaq (driver or firmware package) by its number. Built for NinjaOne, but runs fine by hand.

It downloads `spXXXXXX.exe` from HP, checks it's signed by HP Inc., unpacks it to `C:\SWSetup\SPXXXXXX`, and runs the silent install command HP defines in the SoftPaq's `.cva` file. If there isn't one, it falls back to the SoftPaq's own `/s`.

## NinjaOne

Add it in **Administration > Library > Automation** as a PowerShell script, **Run As: System**, with these script variables:

| Variable | Type | What it does |
|---|---|---|
| SoftPaq Number | String/Text | Required, e.g. `173792` (`sp173792` and `sp173792.exe` also work) |
| Download URL | String/Text | Optional. Overrides HP's FTP path |
| Restart After Install | Checkbox | Restart 5 minutes after a successful install, with a warning to the user |
| Custom Field | String/Text | Optional. Text custom field to write the result to |

## By hand

```powershell
.\Install-HPSoftPaq.ps1 -SoftPaqNumber 173792
```

Run it from an elevated PowerShell.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | Installed |
| 3010 | Installed, restart needed |
| 1 | Bad parameters |
| 2 | Download failed |
| 3 | Signature check failed (file deleted) |
| 4 | Unpack failed |
| other | The installer's own exit code |

## Notes

- A driver SoftPaq can install "successfully" on a model that doesn't have the hardware. Check the device has the part (e.g. a fingerprint reader) before pushing a driver for it.
- SoftPaqs are model-specific. Check the SoftPaq lists your models on HP's support site first.
