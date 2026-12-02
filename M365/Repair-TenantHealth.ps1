#Requires -Version 7.0

<#
.SYNOPSIS
    Fixes tenant health check findings so tenants match the baseline (Config/Baseline.psd1). Counterpart of Test-TenantHealth.ps1.

.DESCRIPTION
    CHANGES TENANTS. Always run with -WhatIf first: it reads every tenant and lists exactly what would change, without changing anything.

    Doubles as the onboarding script: on a new tenant it creates the standard accounts and configures them in one run.

    Per baseline account, per tenant (reads the same state as Test-TenantHealth.ps1, so the two always agree):
      ACCT-<NAME>  creates a missing account on the domain set in the baseline (Default domain, or Initial = onmicrosoft.com),
                   enabled, with a random password that does not have to be changed at first sign-in. Then continues below.
      DOM-<NAME>   accounts with EnforceDomain (csbreakglass) that are not on their baseline domain are reported. With
                   -FixAccountDomain their UPN is changed to <name>@<baseline domain>; the password stays the same, but the
                   sign-in name changes - update the password manager.
      ROLE-<NAME>  assigns each missing baseline role as an active, directory-wide (permanent) assignment.
                   Roles that are not in the baseline are only reported, unless -RemoveExtraRoles is given.
      CAEX-<NAME>  adds the account to the excluded users of every Conditional Access policy that does not exclude it yet
                   (accounts with ExcludeFromConditionalAccess, i.e. csbreakglass). All policy states, including disabled ones.

    Not fixed: duplicate accounts (several UPNs match) are Skipped - resolve them by hand, then re-run. Disabled accounts are
    left disabled (their roles and CA exclusions are still fixed).
    Idempotent: a tenant that already matches the baseline produces no changes.

    Each change is logged with the IDs needed to undo it (role assignment ID; policy ID and its previous excludeUsers) to
    Data/Reports/TenantHealthFix-<timestamp>.csv/.json (TenantHealthFix-WhatIf-... for a dry run).

    PASSWORDS of created accounts are written ONLY to Data/Credentials/NewAccounts-<timestamp>.csv (plain text, readable by
    your user only). They are not in the change log, the tenant logs or on screen. Move them into the password manager and
    delete the file.
    Requirements in each tenant:
      - toolkit app consented with User.ReadWrite.All, RoleManagement.ReadWrite.Directory and Policy.ReadWrite.ConditionalAccess
        (re-run Register-CSPartnerApp, then Get-CSTenant | Grant-CSTenantConsent -Force, after updating the toolkit)
      - your GDAP access includes User Administrator (create accounts), Privileged Role Administrator (role assignments) and Conditional Access Administrator
        (or Security Administrator) for policy changes

.PARAMETER Name
    Tenant display name or domain (wildcards).

.PARAMETER Customer
    Customer name (wildcards).

.PARAMETER Group
    Group tag from the registry.

.PARAMETER TenantId
    One or more tenant IDs.

.PARAMETER ThrottleLimit
    Tenants processed at once. Default 5.

.PARAMETER AccountName
    Only fix these baseline accounts (default: every account in the baseline).

.PARAMETER RemoveExtraRoles
    Also remove directory roles the accounts hold that are not in the baseline.

.PARAMETER FixAccountDomain
    Rename accounts that are not on their baseline domain (EnforceDomain accounts only, i.e. csbreakglass -> onmicrosoft.com).

.PARAMETER PasswordLength
    Length of generated passwords for created accounts. Default 24.

.PARAMETER BaselinePath
    Alternative baseline file. Default Config/Baseline.psd1.

.PARAMETER DeviceCode
    Sign in with the device-code flow instead of the browser.

.EXAMPLE
    .\Repair-TenantHealth.ps1 -WhatIf

    Dry run across all tenants: shows every role assignment and policy change that would be made.

.EXAMPLE
    .\Repair-TenantHealth.ps1 -Customer 'Acme*'

    Applies the fixes to Acme's tenants (asks for confirmation once; add -Confirm:$false to skip the prompt).

.EXAMPLE
    .\Repair-TenantHealth.ps1 -AccountName cstech -RemoveExtraRoles -WhatIf
#>

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param (
    [string[]]$Name,
    [string[]]$Customer,
    [string[]]$Group,
    [string[]]$TenantId,
    [ValidateRange(1, 20)][int]$ThrottleLimit = 5,

    [string[]]$AccountName,

    [switch]$RemoveExtraRoles,

    [switch]$FixAccountDomain,

    [ValidateRange(16, 128)][int]$PasswordLength = 24,

    [string]$BaselinePath,

    [switch]$DeviceCode
)

# Import-Module does not reload a module that is already loaded, so a pwsh window that imported an older toolkit keeps it.
# Reload when the loaded copy is missing commands (this drops the cached sign-in; the script signs in again below).
$toolkit = Join-Path $PSScriptRoot 'Toolkit/CSToolkit.psd1'
Import-Module $toolkit
$loaded = @((Get-Module CSToolkit).ExportedFunctions.Keys)
if ((Import-PowerShellDataFile $toolkit).FunctionsToExport | Where-Object { $_ -notin $loaded }) {
    Write-Host 'Reloading CSToolkit (this window had an older version loaded)...' -ForegroundColor Yellow
    Remove-Module CSToolkit -Force
    Import-Module $toolkit -Force
}

$baselineArgs = @{}
if ($AccountName)  { $baselineArgs.AccountName = $AccountName }
if ($BaselinePath) { $baselineArgs.Path = $BaselinePath }
$accounts = @((Get-CSBaseline @baselineArgs).Accounts)
if ($accounts.Count -eq 0) { Write-Warning 'The baseline has no accounts.'; return }

if (-not (Get-CSSession)) { Connect-CSPartner -DeviceCode:$DeviceCode | Out-Null }

$filter = @{}
foreach ($key in 'Name', 'Customer', 'Group', 'TenantId') {
    if ($PSBoundParameters.ContainsKey($key)) { $filter[$key] = $PSBoundParameters[$key] }
}
$tenants = @(Get-CSTenant @filter)
if ($tenants.Count -eq 0) { Write-Warning 'No tenants matched.'; return }

$dryRun = [bool]$WhatIfPreference
if ($dryRun) {
    Write-Host "Dry run (-WhatIf) on $($tenants.Count) tenant(s): reading only, nothing will be changed." -ForegroundColor Cyan
}
else {
    $plan = "Create missing accounts and assign missing baseline roles ($($accounts.Name -join ', '))"
    if ($RemoveExtraRoles) { $plan += ', remove roles not in the baseline' }
    if ($FixAccountDomain) { $plan += ', rename accounts that are not on their baseline domain' }
    if ($accounts | Where-Object ExcludeFromConditionalAccess) {
        $plan += ", exclude $(($accounts | Where-Object ExcludeFromConditionalAccess).Name -join ', ') from all Conditional Access policies"
    }
    if (-not $PSCmdlet.ShouldProcess("$($tenants.Count) tenant(s)", $plan)) { return }
    Write-Host "Repairing $($tenants.Count) tenant(s)..." -ForegroundColor Cyan
}

# Runs in a separate process per tenant - inputs come in via -ArgumentList. $WhatIfPreference is forwarded by the runner.
# Result: Done | WhatIf (would change) | Skipped (needs a manual fix or a switch) | Failed
$work = {
    param($tenant, $accounts, [bool]$removeExtraRoles, [bool]$fixAccountDomain, [int]$passwordLength)

    $dryRun = [bool]$WhatIfPreference

    # Cryptographically random password: one of each character class, no look-alike characters.
    $newPassword = {
        $sets = 'ABCDEFGHJKLMNPQRSTUVWXYZ', 'abcdefghijkmnopqrstuvwxyz', '23456789', '!@#$%^&*-_=+?'
        $all  = -join $sets
        $rng  = [System.Security.Cryptography.RandomNumberGenerator]
        $chars = [System.Collections.Generic.List[char]]::new()
        foreach ($set in $sets) { $chars.Add($set[$rng::GetInt32($set.Length)]) }
        while ($chars.Count -lt $passwordLength) { $chars.Add($all[$rng::GetInt32($all.Length)]) }
        for ($i = $chars.Count - 1; $i -gt 0; $i--) { $j = $rng::GetInt32($i + 1); $chars[$i], $chars[$j] = $chars[$j], $chars[$i] }
        -join $chars
    }

    # A just-created user takes a moment to replicate; role / CA writes for it are retried on 400 / 404.
    $send = {
        param([scriptblock]$Request, [bool]$NewUser)
        for ($i = 1; ; $i++) {
            try { return & $Request }
            catch {
                if (-not $NewUser -or $i -ge 6 -or $_.FullyQualifiedErrorId -notin 'CSGraph.NotFound', 'CSGraph.Error') { throw }
                Start-Sleep -Seconds (5 * $i)
            }
        }
    }

    $change = {
        param($state, [string]$action, [string]$target, [string]$result, [string]$detail, [string]$objectId, [string]$before)
        [pscustomobject]@{
            PSTypeName        = 'CS.Change'
            TenantId          = $tenant.TenantId
            Tenant            = if ($tenant.DisplayName) { $tenant.DisplayName } else { $tenant.DefaultDomain }
            Customer          = $tenant.Customer
            Account           = $state.Name
            UserPrincipalName = $state.User.userPrincipalName
            Action            = $action
            Target            = $target
            Result            = $result
            Detail            = $detail
            ObjectId          = $objectId      # role assignment / policy ID - for rollback
            Before            = $before        # previous value - for rollback
            Timestamp         = (Get-Date).ToString('s')
        }
    }

    foreach ($s in Get-CSAccountBaselineState -Account $accounts) {
        if ($s.UserError) { & $change $s 'ReadAccount' "$($s.Name)@" 'Failed' $s.UserError; continue }
        $isNew = $false

        # --- create a missing account, then carry on with roles / CA for it ---
        if ($s.Users.Count -eq 0) {
            if ($s.DomainError) { & $change $s 'CreateAccount' "$($s.Name)@" 'Failed' $s.DomainError; continue }
            $upn = "$($s.Name)@$($s.TargetDomain)"
            if ($dryRun) {
                $s.User = [pscustomobject]@{ id = $null; userPrincipalName = $upn }
                & $change $s 'CreateAccount' $upn 'WhatIf' "Would create '$($s.Account.DisplayName)' with a random password." '' ''
            }
            else {
                $password = & $newPassword
                $body = @{
                    accountEnabled    = $true
                    displayName       = $s.Account.DisplayName
                    mailNickname      = $s.Name
                    userPrincipalName = $upn
                    passwordProfile   = @{ password = $password; forceChangePasswordNextSignIn = $false }
                }
                if ($s.Account.PasswordNeverExpires) { $body.passwordPolicies = 'DisablePasswordExpiration' }
                try { $created = Invoke-CSGraph '/users' -Method POST -Body $body }
                catch { & $change $s 'CreateAccount' $upn 'Failed' (Format-CSGraphError $_) '' ''; continue }

                # Credential record: separate object type, kept out of the change log by the caller.
                [pscustomobject]@{
                    PSTypeName        = 'CS.NewAccountCredential'
                    Tenant            = if ($tenant.DisplayName) { $tenant.DisplayName } else { $tenant.DefaultDomain }
                    TenantId          = $tenant.TenantId
                    Customer          = $tenant.Customer
                    UserPrincipalName = $created.userPrincipalName
                    DisplayName       = $created.displayName
                    Password          = $password
                    Created           = (Get-Date).ToString('s')
                }
                $s.User = $created
                $isNew  = $true
                & $change $s 'CreateAccount' $upn 'Done' 'Created. Password saved to the credentials file.' $created.id ''
            }
        }
        elseif ($s.Users.Count -gt 1) {
            & $change $s 'Skip' "$($s.Name)@" 'Skipped' "Several accounts match ($($s.Users.userPrincipalName -join ', ')) - resolve the duplicate, then re-run."
            continue
        }

        # --- domain (existing accounts with EnforceDomain) ---
        if ($s.Account.EnforceDomain -and -not $isNew -and $s.User.id) {
            $oldUpn = $s.User.userPrincipalName
            $newUpn = "$($s.Name)@$($s.TargetDomain)"
            if ($s.DomainError) {
                & $change $s 'RenameAccount' $oldUpn 'Failed' $s.DomainError $s.User.id $oldUpn
            }
            elseif ($s.OnTargetDomain -eq $false) {
                if (-not $fixAccountDomain) {
                    & $change $s 'RenameAccount' $newUpn 'Skipped' "On $(($oldUpn -split '@')[-1]), not the baseline domain - re-run with -FixAccountDomain to rename it." $s.User.id $oldUpn
                }
                elseif ($dryRun) {
                    & $change $s 'RenameAccount' $newUpn 'WhatIf' "Would rename from $oldUpn (sign-in name changes)." $s.User.id $oldUpn
                }
                else {
                    try {
                        Invoke-CSGraph "/users/$($s.User.id)" -Method PATCH -Body @{ userPrincipalName = $newUpn } | Out-Null
                        $s.User.userPrincipalName = $newUpn
                        & $change $s 'RenameAccount' $newUpn 'Done' "Renamed from $oldUpn. Update the sign-in name in the password manager." $s.User.id $oldUpn
                    }
                    catch { & $change $s 'RenameAccount' $newUpn 'Failed' (Format-CSGraphError $_) $s.User.id $oldUpn }
                }
            }
        }

        # --- roles ---
        if ($s.RoleError) {
            & $change $s 'ReadRoles' '' 'Failed' $s.RoleError
        }
        else {
            foreach ($role in $s.MissingRoles) {
                if ($dryRun) { & $change $s 'AddRole' $role.Name 'WhatIf' 'Would assign (active, directory-wide).' '' ''; continue }
                try {
                    $body = @{ principalId = $s.User.id; roleDefinitionId = $role.Id; directoryScopeId = '/' }
                    $assignment = & $send { Invoke-CSGraph '/roleManagement/directory/roleAssignments' -Method POST -Body $body } $isNew
                    & $change $s 'AddRole' $role.Name 'Done' 'Assigned (active, directory-wide).' $assignment.id ''
                }
                catch { & $change $s 'AddRole' $role.Name 'Failed' (Format-CSGraphError $_) '' '' }
            }

            foreach ($role in $s.ExtraRoles) {
                if (-not $removeExtraRoles) {
                    & $change $s 'RemoveRole' $role.Name 'Skipped' 'Not in the baseline - re-run with -RemoveExtraRoles to remove it.' $role.AssignmentId $role.Id
                    continue
                }
                if ($dryRun) { & $change $s 'RemoveRole' $role.Name 'WhatIf' 'Would remove the assignment.' $role.AssignmentId $role.Id; continue }
                try {
                    Invoke-CSGraph "/roleManagement/directory/roleAssignments/$($role.AssignmentId)" -Method DELETE | Out-Null
                    & $change $s 'RemoveRole' $role.Name 'Done' 'Assignment removed.' $role.AssignmentId $role.Id
                }
                catch { & $change $s 'RemoveRole' $role.Name 'Failed' (Format-CSGraphError $_) $role.AssignmentId $role.Id }
            }
        }

        # --- Conditional Access exclusion ---
        if (-not $s.ExcludeFromConditionalAccess) { continue }
        if ($s.CAError) { & $change $s 'ReadConditionalAccess' '' 'Failed' $s.CAError; continue }

        foreach ($p in $s.PoliciesNotExcluded) {
            $target = "$($p.DisplayName) [$($p.State)]"
            $before = $p.ExcludeUsers -join ';'
            if ($dryRun) { & $change $s 'ExcludeFromCA' $target 'WhatIf' 'Would add the account to excluded users.' $p.Id $before; continue }
            try {
                $body = @{ conditions = @{ users = @{ excludeUsers = @(@($p.ExcludeUsers) + $s.User.id | Select-Object -Unique) } } }
                & $send { Invoke-CSGraph "/identity/conditionalAccess/policies/$($p.Id)" -Method PATCH -Body $body } $isNew | Out-Null
                & $change $s 'ExcludeFromCA' $target 'Done' 'Added to excluded users.' $p.Id $before
            }
            catch { & $change $s 'ExcludeFromCA' $target 'Failed' (Format-CSGraphError $_) $p.Id $before }
        }
    }
}

$runs = $tenants | Invoke-CSForEachTenant $work -ArgumentList @($accounts), ([bool]$RemoveExtraRoles), ([bool]$FixAccountDomain), $PasswordLength -ThrottleLimit $ThrottleLimit -WhatIf:$dryRun

# Passwords of created accounts: save them first, to a file only this user can read, before anything else can fail.
$credentials = @($runs | ForEach-Object { $_.Output } | Where-Object { $_.PSObject.Properties['Password'] })
$credentialFile = $null
if ($credentials.Count -gt 0) {
    $WhatIfPreference = $false
    try {
        $credentialDir = Join-Path $PSScriptRoot 'Data/Credentials'
        New-Item -ItemType Directory -Path $credentialDir -Force | Out-Null
        $credentialFile = Join-Path $credentialDir "NewAccounts-$(Get-Date -Format 'yyyyMMdd-HHmmss').csv"
        New-Item -ItemType File -Path $credentialFile -Force | Out-Null
        # Lock the file down before the passwords are written to it.
        if ($IsWindows) {
            $acl = [System.Security.AccessControl.FileSecurity]::new()
            $acl.SetAccessRuleProtection($true, $false)
            $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new(
                    [System.Security.Principal.WindowsIdentity]::GetCurrent().Name, 'FullControl', 'Allow'))
            Set-Acl -LiteralPath $credentialFile -AclObject $acl
        }
        else {
            [System.IO.File]::SetUnixFileMode($credentialFile, [System.IO.UnixFileMode]'UserRead, UserWrite')
        }
        $credentials | Select-Object Tenant, TenantId, Customer, UserPrincipalName, DisplayName, Password, Created |
            Export-Csv -LiteralPath $credentialFile -NoTypeInformation -Encoding utf8
    }
    catch {
        # Never lose a password: the accounts exist now. Show them once so they can be stored by hand.
        Write-Warning "Could not save the credentials file ($($_.Exception.Message)). Store these passwords now - they are not saved anywhere:"
        $credentials | Format-Table Tenant, UserPrincipalName, Password -AutoSize | Out-Host
        $credentialFile = $null
    }
    $WhatIfPreference = $dryRun
}

# Change rows, plus one Failed row for each tenant that could not run at all (token / consent / crash).
$changes = @(foreach ($run in $runs) {
        $run.Output | Where-Object { $_.PSObject.Properties['Action'] -and $_.PSObject.Properties['Result'] }
        if ($run.Status -ne 'Succeeded') {
            [pscustomobject]@{
                TenantId = $run.TenantId; Tenant = $run.Tenant; Customer = $run.Customer; Account = ''; UserPrincipalName = ''
                Action = 'Run'; Target = ''; Result = 'Failed'; Detail = "$($run.Status): $(($run.Errors | Select-Object -First 3) -join ' | ')"
                ObjectId = ''; Before = ''; Timestamp = (Get-Date).ToString('s')
            }
        }
    })

$touched   = @($changes | ForEach-Object { $_.TenantId } | Select-Object -Unique)
$compliant = @($runs | Where-Object { $_.Status -eq 'Succeeded' -and $_.TenantId -notin $touched })

if ($changes.Count -eq 0) {
    Write-Host "Nothing to fix - all $($tenants.Count) tenant(s) match the baseline." -ForegroundColor Green
    return
}

$changes | Sort-Object Tenant, Account, Action, Target | Format-Table Tenant, Account, Action, Target, Result, Detail -AutoSize -Wrap

$count = { param($r) @($changes | Where-Object Result -eq $r).Count }
$summary = 'Tenants already compliant: {0}.  Changes: {1} done, {2} would be made (WhatIf), {3} skipped, {4} failed.' -f `
    $compliant.Count, (& $count 'Done'), (& $count 'WhatIf'), (& $count 'Skipped'), (& $count 'Failed')
Write-Host $summary -ForegroundColor Cyan

# The change log is written even on a dry run: -WhatIf must not suppress the report file.
$WhatIfPreference = $false
$files = $changes | Export-CSResult -Name $(if ($dryRun) { 'TenantHealthFix-WhatIf' } else { 'TenantHealthFix' })
Write-Host "Log: $($files -join ', ')" -ForegroundColor Green

if ($credentialFile) {
    Write-Host "Passwords for $($credentials.Count) new account(s): $credentialFile" -ForegroundColor Yellow
    Write-Host '  Move them into the password manager, then delete the file.' -ForegroundColor Yellow
    Write-Host '  Then sign in once with each new account to prove it works - Test-TenantHealth flags accounts that never signed in (SIGNIN-*).' -ForegroundColor Yellow
}

if ($dryRun) { Write-Host 'Dry run - nothing was changed. Re-run without -WhatIf to apply.' -ForegroundColor Yellow }
else { Write-Host 'Re-run .\Test-TenantHealth.ps1 to confirm.' -ForegroundColor Cyan }
if (& $count 'Failed') {
    Write-Host 'Failures with 403: check the toolkit app has the write permissions (Grant-CSTenantConsent -Force) and your GDAP roles include User Administrator / Privileged Role Administrator / Conditional Access Administrator (renaming a Global Administrator account needs Privileged Authentication Administrator).' -ForegroundColor Yellow
}
