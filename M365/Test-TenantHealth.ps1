#Requires -Version 7.0

<#
.SYNOPSIS
    Tenant health check: verifies each GDAP tenant meets our baseline (Config/Baseline.psd1).

.DESCRIPTION
    Read-only. Today it checks the standard CS accounts (csadmin@, cstech@, csbreakglass@ by default). Per account, per tenant:

    ACCT-<NAME>   account exists
      Pass   exactly one matching account (UPN starts with '<name>@' on any tenant domain), enabled
      Warn   account exists but is disabled, or more than one match (e.g. on two domains)
      Fail   no matching account

    ROLE-<NAME>   account holds exactly its baseline roles (active, directory-wide assignments)
      Pass   every baseline role, nothing else
      Warn   every baseline role, plus extra roles
      Fail   one or more baseline roles missing
      NA     account missing or duplicated - fix ACCT-<NAME> first

    SIGNIN-<NAME> account has signed in successfully - proves the password, MFA and sign-in path actually work
      Pass   a successful sign-in on record (and, with SignInMaxAgeDays - csbreakglass: 90 - recent enough)
      Warn   never signed in (e.g. just created), or last successful sign-in is older than SignInMaxAgeDays
      NA     tenant has no Entra ID P1/P2 (sign-in activity is not available), or account missing / duplicated
      Sign-in activity can take a few hours to appear after a sign-in.

    DOM-<NAME>    account is on its baseline domain (only accounts with EnforceDomain, i.e. csbreakglass on *.onmicrosoft.com)
      Pass   UPN is on that domain
      Warn   UPN is on another domain (e.g. a custom or federated domain) - fix with Repair-TenantHealth.ps1 -FixAccountDomain
      NA     account missing or duplicated

    CAEX-<NAME>   account is excluded from every Conditional Access policy (only accounts with ExcludeFromConditionalAccess, i.e. csbreakglass)
      Pass   every policy (enabled, report-only and disabled) excludes it - directly, through a group, or through a role it holds
      Fail   one or more policies do not exclude it (listed in Affected)
      NA     account missing or duplicated

    Error on any check means it could not be read (GDAP role / consent) - it is never counted as Fail.
    ROLE and CAEX failures can be fixed with .\Repair-TenantHealth.ps1.

    Output: a Tenant x Check grid on screen, plus Data/Reports/TenantHealth-<timestamp>.csv and .json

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
    Only check these baseline accounts (default: every account in the baseline).

.PARAMETER BaselinePath
    Alternative baseline file. Default Config/Baseline.psd1.

.PARAMETER DeviceCode
    Sign in with the device-code flow instead of the browser.

.EXAMPLE
    .\Test-TenantHealth.ps1

.EXAMPLE
    .\Test-TenantHealth.ps1 -Customer 'Acme*' -AccountName csbreakglass
#>

[CmdletBinding()]
param (
    [string[]]$Name,
    [string[]]$Customer,
    [string[]]$Group,
    [string[]]$TenantId,
    [ValidateRange(1, 20)][int]$ThrottleLimit = 5,

    [string[]]$AccountName,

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
Write-Host "Checking $($tenants.Count) tenant(s)..." -ForegroundColor Cyan

# Grid columns, in display order: CheckId -> header.
$columns = [ordered]@{}
foreach ($a in $accounts) {
    $columns["ACCT-$($a.Name.ToUpper())"] = $a.Name
    $columns["ROLE-$($a.Name.ToUpper())"] = "$($a.Name) roles"
    $columns["SIGNIN-$($a.Name.ToUpper())"] = "$($a.Name) sign-in"
    if ($a.EnforceDomain) { $columns["DOM-$($a.Name.ToUpper())"] = "$($a.Name) domain" }
    if ($a.ExcludeFromConditionalAccess) { $columns["CAEX-$($a.Name.ToUpper())"] = "$($a.Name) CA" }
}

# Runs in a separate process per tenant - inputs come in via -ArgumentList.
$work = {
    param($tenant, $accounts)

    $repair = 'Run .\Repair-TenantHealth.ps1 (use -WhatIf first).'

    foreach ($s in Get-CSAccountBaselineState -Account $accounts) {
        $acct     = $s.Name
        $severity = $s.Account.Severity
        $base     = @{ Category = 'Accounts'; Severity = $severity }
        $upns     = @($s.Users | ForEach-Object { '{0}{1}' -f $_.userPrincipalName, $(if ($_.accountEnabled) { '' } else { ' (disabled)' }) })
        $expectedRoles = ($s.Account.Roles.Name -join ', ')

        $acctRow = @{ CheckId = "ACCT-$($acct.ToUpper())"; Title = "$acct@ account exists"; Expected = "$acct@<domain>, enabled" }
        $roleRow = @{ CheckId = "ROLE-$($acct.ToUpper())"; Title = "$acct@ has its baseline roles"; Expected = $expectedRoles }
        $maxAge  = [int]$s.Account.SignInMaxAgeDays
        $signRow = @{ CheckId = "SIGNIN-$($acct.ToUpper())"; Title = $(if ($maxAge) { "$acct@ signed in within $maxAge days" } else { "$acct@ has signed in" })
            Expected = $(if ($maxAge) { "Successful sign-in in the last $maxAge days" } else { 'At least one successful sign-in' }) }
        $wantDomain = if ($s.Account.Domain -eq 'Initial') { '<tenant>.onmicrosoft.com' } elseif ($s.Account.Domain -eq 'Default') { 'the default domain' } else { $s.Account.Domain }
        $domRow  = @{ CheckId = "DOM-$($acct.ToUpper())"; Title = "$acct@ is on $wantDomain"; Expected = "$acct@$wantDomain" }
        $caRow   = @{ CheckId = "CAEX-$($acct.ToUpper())"; Title = "$acct@ excluded from all Conditional Access policies"; Expected = 'Excluded from every policy' }

        # Could not read users at all: every check for this account is Error.
        if ($s.UserError) {
            $rows = @($acctRow, $roleRow, $signRow)
            if ($s.Account.EnforceDomain) { $rows += $domRow }
            if ($s.ExcludeFromConditionalAccess) { $rows += $caRow }
            foreach ($row in $rows) { New-CSResult @base @row -Status Error -Actual 'Unreadable' -Detail $s.UserError }
            continue
        }

        # --- ACCT ---
        $enabled = @($s.Users | Where-Object accountEnabled)
        $status, $detail, $fix = if ($s.Users.Count -eq 0) {
            'Fail', 'No account found on any tenant domain.', 'Run .\Repair-TenantHealth.ps1 to create it (use -WhatIf first).'
        }
        elseif ($enabled.Count -eq 0) {
            'Warn', 'Account exists but is disabled.', 'Enable the account (or confirm it is intentionally disabled).'
        }
        elseif ($s.Users.Count -gt 1) {
            'Warn', "$($s.Users.Count) matching accounts - expected one.", 'Remove or rename the duplicate.'
        }
        else { 'Pass', $null, $null }
        New-CSResult @base @acctRow -Status $status -Actual ($(if ($upns) { $upns -join '; ' } else { 'Missing' })) `
            -Affected $upns -Detail $detail -Remediation $fix

        $notEvaluated = if ($s.Users.Count -eq 0) { "Account missing - see ACCT-$($acct.ToUpper())." }
        elseif ($s.Users.Count -gt 1) { "Several matching accounts - resolve ACCT-$($acct.ToUpper()) first." }

        # --- ROLE ---
        $assigned = if ($s.AssignedRoles) { ($s.AssignedRoles.Name | Sort-Object) -join ', ' } else { 'None' }
        if ($notEvaluated) {
            New-CSResult @base @roleRow -Status NA -Detail $notEvaluated
        }
        elseif ($s.RoleError) {
            New-CSResult @base @roleRow -Status Error -Actual 'Unreadable' -Detail $s.RoleError
        }
        elseif ($s.MissingRoles) {
            $detail = "Missing: $($s.MissingRoles.Name -join ', ')."
            if ($s.ExtraRoles) { $detail += " Extra: $($s.ExtraRoles.Name -join ', ')." }
            New-CSResult @base @roleRow -Status Fail -Actual $assigned -Affected $s.MissingRoles.Name -Detail $detail -Remediation $repair
        }
        elseif ($s.ExtraRoles) {
            New-CSResult @base @roleRow -Status Warn -Actual $assigned -Affected $s.ExtraRoles.Name `
                -Detail "Extra roles not in the baseline: $($s.ExtraRoles.Name -join ', ')." `
                -Remediation 'Remove them, or run .\Repair-TenantHealth.ps1 -RemoveExtraRoles (use -WhatIf first).'
        }
        else {
            New-CSResult @base @roleRow -Status Pass -Actual $assigned
        }

        # --- SIGNIN ---
        if ($notEvaluated) {
            New-CSResult @base @signRow -Status NA -Detail $notEvaluated
        }
        elseif ($s.SignInUnavailable) {
            New-CSResult @base @signRow -Status NA -Actual 'Not available' -Detail 'Sign-in activity needs Entra ID P1/P2 in the tenant. Test the sign-in by hand.'
        }
        elseif ($s.SignInError) {
            New-CSResult @base @signRow -Status Error -Actual 'Unreadable' -Detail $s.SignInError
        }
        else {
            $upn  = $s.User.userPrincipalName
            $test = "Sign in once as $upn with the password from the password manager (complete MFA / passkey registration if prompted)."
            if (-not $s.LastSignIn) {
                New-CSResult @base @signRow -Status Warn -Actual 'Never' -Affected $upn `
                    -Detail 'No successful sign-in on record - the account has never been tested. (New sign-ins can take a few hours to show.)' -Remediation $test
            }
            else {
                $days   = [int][math]::Floor(((Get-Date).ToUniversalTime() - $s.LastSignIn).TotalDays)
                $actual = '{0:yyyy-MM-dd HH:mm} UTC ({1} days ago){2}' -f $s.LastSignIn, $days, $(if ($s.SignInIncludesFailed) { ' - may be a failed attempt' } else { '' })
                if ($maxAge -and $days -gt $maxAge) {
                    New-CSResult @base @signRow -Status Warn -Actual $actual -Affected $upn `
                        -Detail "Last successful sign-in is older than $maxAge days." -Remediation $test
                }
                else {
                    New-CSResult @base @signRow -Status Pass -Actual $actual
                }
            }
        }

        # --- DOM ---
        if ($s.Account.EnforceDomain) {
            if ($notEvaluated) {
                New-CSResult @base @domRow -Status NA -Detail $notEvaluated
            }
            elseif ($s.DomainError) {
                New-CSResult @base @domRow -Status Error -Actual $s.User.userPrincipalName -Detail $s.DomainError
            }
            elseif ($s.OnTargetDomain) {
                New-CSResult @base @domRow -Status Pass -Actual $s.User.userPrincipalName
            }
            else {
                New-CSResult @base @domRow -Status Warn -Actual $s.User.userPrincipalName -Affected $s.User.userPrincipalName `
                    -Detail "Not on $wantDomain - a custom or federated domain can break emergency sign-in." `
                    -Remediation "Rename to $acct@$($s.TargetDomain): .\Repair-TenantHealth.ps1 -FixAccountDomain (use -WhatIf first)."
            }
        }

        # --- CAEX ---
        if (-not $s.ExcludeFromConditionalAccess) { continue }
        $caBase = @{ Category = 'ConditionalAccess'; Severity = 'High' }
        if ($notEvaluated) {
            New-CSResult @caBase @caRow -Status NA -Detail $notEvaluated
        }
        elseif ($s.CAError) {
            New-CSResult @caBase @caRow -Status Error -Actual 'Unreadable' -Detail $s.CAError
        }
        elseif ($s.PoliciesNotExcluded) {
            $names = @($s.PoliciesNotExcluded | ForEach-Object { "$($_.DisplayName) [$($_.State)]" })
            New-CSResult @caBase @caRow -Status Fail -Actual "$($names.Count) of $($s.PoliciesChecked) policies do not exclude it" `
                -Affected $names -Detail "Not excluded from: $($names -join '; ')" -Remediation $repair
        }
        else {
            $actual = if ($s.PoliciesChecked -eq 0) { 'No Conditional Access policies' } else { "Excluded from all $($s.PoliciesChecked) policies" }
            New-CSResult @caBase @caRow -Status Pass -Actual $actual
        }
    }
}

$results = $tenants | Invoke-CSForEachTenant $work -ArgumentList (, $accounts) -ThrottleLimit $ThrottleLimit | Expand-CSTenantRun

# Grid: one row per tenant, one column per check.
$grid = $results | Group-Object TenantId | ForEach-Object {
    $row = [ordered]@{ Tenant = $_.Group[0].Tenant; Customer = $_.Group[0].Customer }
    foreach ($checkId in $columns.Keys) {
        $r = $_.Group | Where-Object CheckId -eq $checkId | Select-Object -First 1
        # Tenants that failed to run at all (RUN-* rows) have no per-check rows.
        $row[$columns[$checkId]] = if ($r) { $r.Status } else { ($_.Group | Select-Object -First 1).Status }
    }
    [pscustomobject]$row
}
$grid | Sort-Object Tenant | Format-Table -AutoSize

$problems = $results | Where-Object Status -notin 'Pass', 'NA'
if ($problems) {
    Write-Host 'Needs attention:' -ForegroundColor Yellow
    $problems | Sort-Object Tenant, CheckId | Format-Table Tenant, Status, Title, Actual, Detail -AutoSize -Wrap
    if ($problems | Where-Object { $_.CheckId -match '^(ACCT|ROLE|DOM|CAEX)-' -and $_.Status -in 'Fail', 'Warn' }) {
        Write-Host 'Account, role and Conditional Access findings can be fixed with .\Repair-TenantHealth.ps1 -WhatIf (then without -WhatIf).' -ForegroundColor Cyan
    }
}
else {
    Write-Host 'All tenants match the baseline.' -ForegroundColor Green
}

$files = $results | Export-CSResult -Name 'TenantHealth'
Write-Host "Report: $($files -join ', ')" -ForegroundColor Green
