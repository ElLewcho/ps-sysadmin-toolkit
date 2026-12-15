# ps-sysadmin-toolkit

PowerShell scripts for Windows endpoint repair and management, written to run at scale from an RMM tool (NinjaOne, Intune, PDQ and so on) as SYSTEM.

## Scripts

| Script | What it does |
|---|---|
| [Repair-ComponentStore](scripts/Repair-ComponentStore/) | Repairs the Windows component store with DISM, then retries a failed update. Try this first for `0x800f081f` update failures. |
| [Invoke-InPlaceRepair](scripts/Invoke-InPlaceRepair/) | Silent in-place upgrade (keeps apps, files and settings) for devices where DISM can't fix the component store. Picks the right ISO per language, shows progress, and cleans up after itself. |

Each script's folder has a README with usage, parameters and exit codes.

## Fixing updates that keep failing with 0x800f081f

1. Run **Repair-ComponentStore** with the failing KB.
2. If it exits with `2` or `4`, run **Invoke-InPlaceRepair** with a matching Windows ISO.

## Requirements

- **PowerShell:** Windows PowerShell 5.1.
- **Permissions:** run as administrator or SYSTEM.
- **OS:** tested on Windows 11.

## Contributing

Issues and pull requests are welcome. Please keep scripts self-contained (one `.ps1` per folder, no external modules), and document the parameters and exit codes in the script's README.

## Licence

[MIT](LICENSE). Provided as-is, without warranty: test on your own devices before running across a fleet.
