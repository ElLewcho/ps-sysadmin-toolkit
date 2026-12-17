# Set-LoginBanner

Shows a message on the Windows sign-in screen (the notice users click OK on before signing in). By default it's removed automatically at the next restart, and any notice that was there before is put back.

## NinjaOne

Add it in **Administration > Library > Automation** as a PowerShell script, **Run As: System**, with these script variables:

| Variable | Type | What it does |
|---|---|---|
| Title | String/Text | Heading of the notice (optional) |
| Message | String/Text | The notice text (required unless Clear is ticked) |
| Keep After Reboot | Checkbox | Don't remove it at the next restart |
| Clear | Checkbox | Remove the notice now and put back any previous one |

## By hand

```powershell
.\Set-LoginBanner.ps1 -Title 'NOTICE' -Message 'Please restart this PC today.'
.\Set-LoginBanner.ps1 -Message 'Maintenance on Friday.' -KeepAfterReboot
.\Set-LoginBanner.ps1 -Clear
```

Run it from an elevated PowerShell.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | Done |
| 1 | Not run as administrator or System |
| 2 | Failed (see output) |
| 3 | No Message given |

## Notes

- The notice is removed by a SYSTEM task at start-up, which carries its commands inside itself, so there's no script file a user could change.
- Only a real **Restart** removes it. A **Shut down** with Fast Startup on isn't a full start.
- If a Group Policy sets a sign-in notice, it will overwrite this one at the next policy refresh.
