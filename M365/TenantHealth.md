# Tenant health check and repair

Two scripts that keep every GDAP customer tenant on the same baseline:

| Script | What it does | Changes tenants? |
|---|---|---|
| `Test-TenantHealth.ps1` | Checks every selected tenant against the baseline and reports what passes or fails | No (read-only) |
| `Repair-TenantHealth.ps1` | Fixes what the health check reports. On a new tenant it is the onboarding script | **Yes** (always run with `-WhatIf` first) |

Both read the same baseline (`Config/Baseline.psd1`) and look at tenants the same way (`Get-CSAccountBaselineState` in the toolkit).
Anything the health check flags is exactly what the repair fixes, and a tenant the repair has fixed passes the health check.

---

## The baseline

Defined in [`Config/Baseline.psd1`](Config/Baseline.psd1). Edit that file to change what is checked **and** what gets fixed.

| Account | Created on | Roles (active, directory-wide) | Conditional Access | Sign-in | Other |
|---|---|---|---|---|---|
| `csadmin@` | tenant's default domain | Global Administrator | - | signed in at least once | |
| `cstech@` | tenant's default domain | Microsoft Entra Joined Device Local Administrator, SharePoint Administrator, Global Reader | - | signed in at least once | |
| `csbreakglass@` | `<tenant>.onmicrosoft.com` (enforced) | Global Administrator | excluded from **every** policy | signed in within the last **90 days** | password never expires |

How accounts are matched and evaluated:

- An account is found by UPN prefix (`csadmin@...`) on any of the tenant's domains.
- Only **active, directory-wide** role assignments count. PIM-eligible roles, roles scoped to an administrative unit, and roles held through a group don't.
- A CA exclusion counts if the account is excluded directly, through a group it belongs to, or through a role it holds. Policies in every
  state are checked (on, report-only and off), so a policy that gets switched on later can't lock the break-glass account out.

---

## Test-TenantHealth.ps1

Read-only. For each selected tenant and each baseline account it runs these checks:

| Check | Pass | Warn | Fail | NA |
|---|---|---|---|---|
| `ACCT-<NAME>` account exists | exactly one match, enabled | disabled, or several matches (e.g. on two domains) | no account | - |
| `ROLE-<NAME>` baseline roles | exactly the baseline roles | baseline roles plus extra ones | a baseline role is missing | account missing or duplicated |
| `SIGNIN-<NAME>` has signed in | a successful sign-in on record (csbreakglass: within 90 days) | never signed in, or csbreakglass's last sign-in is older than 90 days | - | no Entra ID P1/P2 in the tenant, or account missing / duplicated |
| `DOM-<NAME>` on its domain (csbreakglass only) | on a `*.onmicrosoft.com` domain | on a custom or federated domain | - | account missing or duplicated |
| `CAEX-<NAME>` excluded from CA (csbreakglass only) | excluded from every policy | - | at least one policy doesn't exclude it (listed) | account missing or duplicated |

About `SIGNIN`:

- Creating an account doesn't prove it works. A successful sign-in shows that the password, MFA and sign-in path are good.
  Microsoft recommends testing break-glass sign-in regularly, hence the 90 days.
- Only **successful** sign-ins count, interactive or non-interactive. A failed attempt doesn't make the account look tested.
- Last sign-in data is only available on tenants with **Entra ID P1/P2**. Elsewhere the check is NA ("test the sign-in by hand").
- A new sign-in can take a few hours to show up.

**Error** means the check could not be read in that tenant (missing GDAP role or app consent). It is never counted as a Fail.
A tenant that could not be reached at all (token or consent problem) gets a `RUN-001` Error row instead.

### Output

- On screen: a grid with one row per tenant and one column per check, then a *Needs attention* list of everything that isn't Pass or NA.
- Report files: `Data/Reports/TenantHealth-<timestamp>.csv` and `.json`. Each row has the status, expected and actual values, the
  affected items, and how to fix it.
- Per-tenant run logs: `Data/Logs/<timestamp>/<tenant>.log`.

### Parameters

| Parameter | Description |
|---|---|
| `-Name <string[]>` | Tenant display name or domain. Wildcards allowed |
| `-Customer <string[]>` | Customer name from the registry. Wildcards allowed |
| `-Group <string[]>` | Group tag from the registry |
| `-TenantId <string[]>` | One or more tenant IDs |
| `-AccountName <string[]>` | Only check these baseline accounts, e.g. `csbreakglass`. Default: all |
| `-ThrottleLimit <int>` | Tenants processed at once (1-20). Default 5 |
| `-BaselinePath <string>` | Use a different baseline file. Default `Config/Baseline.psd1` |
| `-DeviceCode` | Sign in with the device-code flow instead of the browser |

With no tenant filter, every enabled tenant with active GDAP in `Config/tenants.csv` is checked. Filters combine with AND.

### Examples

```powershell
# All tenants
.\Test-TenantHealth.ps1

# One customer
.\Test-TenantHealth.ps1 -Customer 'Acme*'

# Only the break-glass account, across all Dental tenants
.\Test-TenantHealth.ps1 -Group Dental -AccountName csbreakglass

# A single tenant by domain
.\Test-TenantHealth.ps1 -Name contoso.onmicrosoft.com
```

---

## Repair-TenantHealth.ps1

**Changes tenants.** With `-WhatIf` it reads everything and lists exactly what it would do, without changing anything.
Without `-WhatIf` it asks for confirmation once before starting. Add `-Confirm:$false` to skip the prompt.

### What it fixes

For each selected tenant and each baseline account, in this order:

1. **Missing account → create it** (`ACCT`). The account is created on its baseline domain (csadmin / cstech on the default domain,
   csbreakglass on onmicrosoft.com). It is enabled, gets a random password and isn't forced to change it at first sign-in. csbreakglass's
   password is set never to expire. The new account then goes through steps 3 and 4 in the same run.
2. **Wrong domain → report it, or rename it** (`DOM`, csbreakglass only). By default it is reported as Skipped. With `-FixAccountDomain`
   the UPN becomes `csbreakglass@<tenant>.onmicrosoft.com`. The password stays the same, but the sign-in name changes.
3. **Missing roles → assign them** (`ROLE`), as active, permanent, directory-wide assignments.
   **Extra roles** are reported as Skipped, and removed only with `-RemoveExtraRoles`.
4. **Not excluded from CA → add the exclusion** (`CAEX`, csbreakglass only). The account is added to the excluded users of every
   policy that doesn't exclude it yet.

Not fixed:

- **Sign-in (`SIGNIN`)**: someone has to sign in as the account. After creating accounts the script reminds you to do this.

- **Duplicate accounts** (several UPNs match) are reported as Skipped. Resolve them by hand.
- **Disabled accounts** are left disabled. Their roles and CA exclusions are still fixed.

Re-running is safe. A tenant that already matches the baseline produces no changes.

### Output

| Output | Location | Contents |
|---|---|---|
| On screen | - | One row per change: Tenant, Account, Action, Target, Result (`Done`, `WhatIf`, `Skipped` or `Failed`), Detail. Then a summary |
| Change log | `Data/Reports/TenantHealthFix-<timestamp>.csv/.json` (dry run: `TenantHealthFix-WhatIf-...`) | Every change, with the IDs needed to undo it: role assignment ID, policy ID and the policy's previous `excludeUsers`, the old UPN for renames |
| **Passwords** | `Data/Credentials/NewAccounts-<timestamp>.csv` | Only written when accounts were created. See below |

#### Passwords of created accounts

- Written **only** to `Data/Credentials/NewAccounts-<timestamp>.csv`. They never appear in the change log, the tenant logs or on screen.
- The file is locked to your user before anything is written to it (`chmod 600` on Linux/macOS; an ACL for your account only on Windows).
  `Data/` is git-ignored.
- The file is **plain text**. Move the passwords into the password manager, then delete the file.
- If the file can't be written, the passwords are shown on screen once, so they aren't lost. The accounts already exist at that point.

### Parameters

| Parameter | Description |
|---|---|
| `-WhatIf` | Dry run: read everything, list every change it would make, change nothing |
| `-Confirm:$false` | Skip the one confirmation prompt before changes are made |
| `-Name <string[]>` | Tenant display name or domain. Wildcards allowed |
| `-Customer <string[]>` | Customer name from the registry. Wildcards allowed |
| `-Group <string[]>` | Group tag from the registry |
| `-TenantId <string[]>` | One or more tenant IDs |
| `-AccountName <string[]>` | Only fix these baseline accounts. Default: all |
| `-RemoveExtraRoles` | Also remove directory roles the accounts hold that aren't in the baseline |
| `-FixAccountDomain` | Rename accounts that aren't on their baseline domain (csbreakglass → onmicrosoft.com) |
| `-PasswordLength <int>` | Length of generated passwords for new accounts (16-128). Default 24 |
| `-ThrottleLimit <int>` | Tenants processed at once (1-20). Default 5 |
| `-BaselinePath <string>` | Use a different baseline file. Default `Config/Baseline.psd1` |
| `-DeviceCode` | Sign in with the device-code flow instead of the browser |

### Use cases

**Onboard a new customer tenant**

```powershell
Sync-CSTenantRegistry                                        # pick up the new GDAP relationship
Get-CSTenant -TenantId <id> | Grant-CSTenantConsent          # consent the toolkit app there
.\Repair-TenantHealth.ps1 -TenantId <id> -WhatIf             # review: create 3 accounts, roles, CA exclusions
.\Repair-TenantHealth.ps1 -TenantId <id>                     # apply
# store the passwords from Data/Credentials/NewAccounts-*.csv in the password manager, delete the file
# sign in once as each new account (complete MFA / passkey registration) to prove it works
.\Test-TenantHealth.ps1 -TenantId <id>                       # confirm everything passes (sign-ins can take a few hours to show)
```

**Routine clean-up across all tenants**

```powershell
.\Test-TenantHealth.ps1                    # see where things stand
.\Repair-TenantHealth.ps1 -WhatIf          # review the planned changes (and the TenantHealthFix-WhatIf report)
.\Repair-TenantHealth.ps1                  # apply
.\Test-TenantHealth.ps1                    # confirm
```

**Only make sure break-glass is excluded from CA and on onmicrosoft.com**

```powershell
.\Repair-TenantHealth.ps1 -AccountName csbreakglass -FixAccountDomain -WhatIf
.\Repair-TenantHealth.ps1 -AccountName csbreakglass -FixAccountDomain
```

**Strip roles cstech shouldn't have (least privilege)**

```powershell
.\Repair-TenantHealth.ps1 -AccountName cstech -RemoveExtraRoles -WhatIf
```

**Unattended run for one customer, no prompt**

```powershell
.\Repair-TenantHealth.ps1 -Customer 'Acme*' -Confirm:$false
```

### Undoing a change

Use the change log (`TenantHealthFix-*.csv`):

| Action | `ObjectId` | `Before` | To undo |
|---|---|---|---|
| `CreateAccount` | new user ID | - | delete the user |
| `AddRole` | role assignment ID | - | delete that role assignment |
| `RemoveRole` | old assignment ID | role template ID | re-assign that role |
| `ExcludeFromCA` | policy ID | previous `excludeUsers` | restore that list on the policy |
| `RenameAccount` | user ID | old UPN | set the UPN back |

---

## Requirements

**Toolkit app permissions** (delegated, consented in each customer tenant). The health check uses the read permissions already in place.
The repair also needs:

- `User.ReadWrite.All` to create accounts
- `RoleManagement.ReadWrite.Directory` to assign and remove roles
- `Policy.ReadWrite.ConditionalAccess` to add CA exclusions

To roll these out after updating the toolkit:

```powershell
Import-Module ./Toolkit/CSToolkit.psd1
Register-CSPartnerApp
Disconnect-CSPartner; Connect-CSPartner
Get-CSTenant | Grant-CSTenantConsent -Force
```

**GDAP roles** for your account in each customer relationship:

| Needed for | Role |
|---|---|
| Health check | Global Reader (or the equivalent read roles) |
| Creating accounts | User Administrator |
| Assigning / removing roles | Privileged Role Administrator |
| CA exclusions | Conditional Access Administrator (or Security Administrator) |
| `-FixAccountDomain` on an account that already holds Global Administrator | Privileged Authentication Administrator |

A `Failed` row with a 403 error almost always means one of these permissions or roles is missing in that tenant.

---

## Changing the baseline

Edit `Config/Baseline.psd1`. Each account supports:

| Key | Meaning |
|---|---|
| `Name` | UPN prefix, the part before `@` |
| `DisplayName` | Display name used when the account is created |
| `Domain` | `Default`, `Initial` (onmicrosoft.com) or a verified domain name. Where the account is created |
| `EnforceDomain` | `$true`: the account must be on that domain (`DOM` check, `-FixAccountDomain`) |
| `Roles` | Role names. Each must be listed in `RoleTemplates` with its built-in template ID |
| `ExcludeFromConditionalAccess` | `$true`: the account must be excluded from every CA policy (`CAEX` check) |
| `PasswordNeverExpires` | `$true`: created with password expiry disabled |
| `SignInMaxAgeDays` | Last successful sign-in must be within this many days (`SIGNIN` check). Not set: at least one sign-in ever |
| `Severity` | Severity used in the health check results. Default `Medium` |

To add a role, add its name and template ID to `RoleTemplates`
([Entra built-in roles reference](https://learn.microsoft.com/entra/identity/role-based-access-control/permissions-reference)),
then list it under the account. Both scripts pick up the change on their next run.
