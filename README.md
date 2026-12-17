# ps-sysadmin-toolkit

PowerShell scripts for Windows endpoint repair and management, written to run at scale from an RMM tool (NinjaOne, Intune, PDQ and so on) as SYSTEM.

## Scripts

| Script | What it does |
|---|---|
| [Repair-ComponentStore](scripts/Repair-ComponentStore/) | Repairs the Windows component store with DISM, then retries a failed update. Try this first for `0x800f081f` update failures. |
| [Invoke-InPlaceRepair](scripts/Invoke-InPlaceRepair/) | Silent in-place upgrade (keeps apps, files and settings) for devices where DISM can't fix the component store. Verifies the ISO (SHA-256 and signature), only uses media that matches the device, shows progress, has hard timeouts, and checks the result after the restart. |
| [Install-HPSoftPaq](scripts/Install-HPSoftPaq/) | Silently installs an HP SoftPaq (driver or firmware) by number. Checks the HP signature and uses HP's own silent install command. Built for NinjaOne. |
| [Install-DellUpdate](scripts/Install-DellUpdate/) | Silently installs a Dell Update Package (driver, BIOS or firmware) from its download link. Checks the Dell signature; handles BitLocker for BIOS updates. Built for NinjaOne. |
| [Set-LoginBanner](scripts/Set-LoginBanner/) | Shows a message on the Windows sign-in screen, removed automatically at the next restart. Built for NinjaOne. |

Each script's folder has a README with usage, parameters and exit codes.

## Requirements

- **PowerShell:** Windows PowerShell 5.1.
- **Permissions:** run as administrator or SYSTEM.
- **OS:** tested on Windows 11.

## Contributing

Issues and pull requests are welcome. Please keep scripts self-contained (one `.ps1` per folder, no external modules), and document the parameters and exit codes in the script's README.

## Licence

[MIT](LICENSE). Provided as-is, without warranty: test on your own devices before running across a fleet.
