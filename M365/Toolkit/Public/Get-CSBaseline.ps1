function Get-CSBaseline {
    <#
    .SYNOPSIS
        Loads the tenant baseline (Config/Baseline.psd1): the standard accounts, their roles, and which must be excluded from Conditional Access.

    .DESCRIPTION
        Validates the file and resolves role names to built-in role template IDs, so a typo fails here instead of in every tenant.
        Returns one object with an Accounts list; each account has Name, DisplayName, Domain, EnforceDomain, Roles (Name + Id),
        ExcludeFromConditionalAccess, PasswordNeverExpires, SignInMaxAgeDays (0 = no age limit) and Severity.
        The objects are plain data, so they can be passed to Invoke-CSForEachTenant with -ArgumentList.

    .PARAMETER AccountName
        Only return these accounts (must exist in the baseline).

    .EXAMPLE
        (Get-CSBaseline).Accounts | Format-Table Name, @{ n = 'Roles'; e = { $_.Roles.Name -join ', ' } }, ExcludeFromConditionalAccess
    #>
    [CmdletBinding()]
    param (
        [string[]]$AccountName,

        [string]$Path = (Join-Path $script:ConfigPath 'Baseline.psd1')
    )

    if (-not (Test-Path -LiteralPath $Path)) { throw "Baseline file not found at $Path." }
    $data      = Import-PowerShellDataFile -LiteralPath $Path
    $templates = $data.RoleTemplates
    if (-not $templates) { $templates = @{} }

    $accounts = foreach ($a in @($data.Accounts)) {
        if ("$($a.Name)" -notmatch '^[A-Za-z0-9._-]+$') { throw "Baseline: account name '$($a.Name)' is not a valid UPN prefix." }

        $roles = foreach ($roleName in @($a.Roles | Where-Object { $_ })) {
            if (-not $templates.ContainsKey($roleName)) {
                throw "Baseline: account '$($a.Name)' lists role '$roleName', which is not in RoleTemplates. Add its template ID there."
            }
            [pscustomobject]@{ Name = $roleName; Id = $templates[$roleName] }
        }

        $domain = if ($a.Domain) { "$($a.Domain)" } else { 'Default' }
        if ($domain -notin 'Default', 'Initial' -and $domain -notmatch '^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$') {
            throw "Baseline: account '$($a.Name)' has Domain '$domain' - use Default, Initial or a domain name."
        }

        [pscustomobject]@{
            PSTypeName                   = 'CS.BaselineAccount'
            Name                         = $a.Name
            DisplayName                  = if ($a.DisplayName) { "$($a.DisplayName)" } else { $a.Name }
            Domain                       = $domain
            EnforceDomain                = [bool]$a.EnforceDomain
            Roles                        = @($roles)
            ExcludeFromConditionalAccess = [bool]$a.ExcludeFromConditionalAccess
            PasswordNeverExpires         = [bool]$a.PasswordNeverExpires
            SignInMaxAgeDays             = [int]$a.SignInMaxAgeDays
            Severity                     = if ($a.Severity) { $a.Severity } else { 'Medium' }
        }
    }
    $accounts = @($accounts)

    $dupes = $accounts | Group-Object Name | Where-Object Count -gt 1
    if ($dupes) { throw "Baseline: account '$($dupes[0].Name)' is listed more than once." }

    if ($AccountName) {
        $unknown = $AccountName | Where-Object { $_ -notin $accounts.Name }
        if ($unknown) { throw "Not in the baseline: $($unknown -join ', '). Known accounts: $($accounts.Name -join ', ')." }
        $accounts = @($accounts | Where-Object Name -in $AccountName)
    }

    [pscustomobject]@{
        PSTypeName = 'CS.Baseline'
        Path       = $Path
        Accounts   = $accounts
    }
}
