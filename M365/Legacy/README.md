# Legacy scripts

Single-tenant scripts from before the CSToolkit. They still work, but they are **not part of the toolkit system**:

- They sign in with `Connect-MgGraph` / `Connect-ExchangeOnline` as you, against **one tenant at a time** (whichever you pick at the prompt),
  instead of `Connect-CSPartner` + the CS Toolkit app over GDAP.
- They don't use the tenant registry (`Get-CSTenant`), the per-tenant runner (`Invoke-CSForEachTenant`) or `New-CSResult` / `Export-CSResult`.
- They need the Microsoft Graph PowerShell SDK and/or ExchangeOnlineManagement modules installed.
- Most write their CSV to the current directory; `FetchF1Users.ps1` writes to `M365/Data`.

New work goes in the toolkit (start from `../Templates/Script.template.ps1`). When a legacy script is ported, delete it here.

## Inventory

| Script | What it does | Signs in with | Changes tenant? | `-WhatIf` | Port notes |
|---|---|---|---|---|---|
| `AddUsersToGroup.ps1` | Adds members/guests from a CSV to a group | Graph SDK | Yes | Custom switch | Per-tenant, CSV-driven. Port: Graph only |
| `DisableAndRemoveLicenses.ps1` | Removes all licenses (optionally disables) users in a CSV | Graph SDK | Yes | Yes | Offboarding candidate. Port: Graph only |
| `EnumerateSharepointFolders.ps1` | Exports the folder tree of every library in a site | Graph SDK | No | - | Needs `Sites.Read.All` / `Files.Read.All` in the toolkit app |
| `ExportCalendar.ps1` | Exports a shared calendar's events for a date range | Graph SDK | No | - | Hard-coded default mailbox. Needs `Calendars.Read` |
| `FetchUsers.ps1` | Enabled members with sign-ins, friendly license names, manager | Graph SDK | No | - | Good multi-tenant report candidate. Uses `SkuFriendlyNames.csv` |
| `FetchSharedMailboxes.ps1` | Shared mailboxes with licenses, sign-ins, optional delegates | Graph SDK + EXO | No | - | Needs Exchange Online, which the toolkit does not do yet |
| `FetchF1Users.ps1` | Finds F1 users visible in the GAL without a mailbox; hides / restores | Graph SDK + EXO | Hide/Restore modes | Yes | Needs Exchange Online |
| `HideLicensedUsersFromGAL.ps1` | Hides users holding given SKUs from the GAL | Graph SDK + EXO | Yes | Yes | Overlaps `FetchF1Users.ps1`. Needs Exchange Online |
| `New-AllStaffGroups.ps1` | Creates allstaff@ dynamic DL + test DL with allowed external senders | EXO | Yes | Custom switch | Needs Exchange Online |
| `UpdateUsers.ps1` | Updates job title / department / office from a CSV | Graph SDK | Yes | Yes | Per-tenant, CSV-driven. Port: Graph only |
| `SkuFriendlyNames.csv` | SKU GUID to product name lookup | - | - | - | Used by `FetchUsers.ps1`, `FetchSharedMailboxes.ps1`. Move to `Config/` when a toolkit script needs it |

"Graph only" scripts are the easiest to port: `Invoke-CSGraph` covers them once the toolkit app has the scopes they need.
Scripts that need Exchange Online wait until the toolkit can mint Exchange tokens.
