function Get-CSAccountBaselineState {
    <#
    .SYNOPSIS
        Reads the current tenant's standard accounts and compares them with the baseline: roles held, roles missing / extra,
        and Conditional Access policies that do not exclude the account.

    .DESCRIPTION
        Read-only. Runs in the current tenant context (inside Invoke-CSForEachTenant, or after Set-CSContext). Shared by
        Test-TenantHealth.ps1 (turns the state into results) and Repair-TenantHealth.ps1 (acts on it), so both always agree.

        One object per baseline account:
          Users                 every user whose UPN starts with '<Name>@' (any domain)
          User                  the account, when exactly one matched; roles and CA are only read then
          AssignedRoles         active, directory-wide role assignments (AssignmentId, Id = role template ID, Name)
          MissingRoles          baseline roles not assigned (Name, Id)
          ExtraRoles            assigned roles not in the baseline
          PoliciesChecked       number of CA policies examined (accounts with ExcludeFromConditionalAccess only)
          PoliciesNotExcluded   CA policies (any state) that exclude the account neither directly, via a group it is a
                                (transitive) member of, nor via a role it holds. Id, DisplayName, State, ExcludeUsers
          TargetDomain          the domain the baseline wants (Default / Initial / named, resolved for this tenant) - set for
                                missing accounts (where to create them) and for accounts with EnforceDomain
          OnTargetDomain        EnforceDomain accounts only: $true / $false ($null = not evaluated). For Initial, any
                                *.onmicrosoft.com domain counts
          LastSignIn            last SUCCESSFUL sign-in (UTC), $null = never. Interactive and non-interactive both count
          SignInIncludesFailed  $true when the tenant only returned lastSignInDateTime, which also counts failed attempts
          SignInUnavailable     $true when the tenant has no Entra ID P1/P2 (sign-in activity is a premium feature)
          UserError / RoleError / CAError / DomainError / SignInError   set when that part could not be read (GDAP role / consent) - not a failure

        A missing account (no match) has every baseline role in MissingRoles and every CA policy in PoliciesNotExcluded - that
        is what the repair script must do after creating it. Duplicate accounts (several matches) are not evaluated.

        Only direct, active assignments count: PIM-eligible roles and roles held through a role-assignable group do not.

    .EXAMPLE
        Set-CSContext -Tenant (Get-CSTenant -Name contoso*) ; Get-CSAccountBaselineState -Account (Get-CSBaseline).Accounts
    #>
    [CmdletBinding()]
    param (
        # Accounts from Get-CSBaseline (.Accounts).
        [Parameter(Mandatory)]
        [object[]]$Account
    )

    $states = @(foreach ($a in $Account) {
            [pscustomobject]@{
                PSTypeName                   = 'CS.AccountState'
                Name                         = $a.Name
                Account                      = $a
                ExcludeFromConditionalAccess = [bool]$a.ExcludeFromConditionalAccess
                Users                        = @()
                User                         = $null
                UserError                    = $null
                AssignedRoles                = @()
                MissingRoles                 = @()
                ExtraRoles                   = @()
                RoleError                    = $null
                PoliciesChecked              = 0
                PoliciesNotExcluded          = @()
                CAError                      = $null
                TargetDomain                 = $null
                OnTargetDomain               = $null
                DomainError                  = $null
                SignInChecked                = $false
                LastSignIn                   = $null
                SignInIncludesFailed         = $false
                SignInUnavailable            = $false
                SignInError                  = $null
            }
        })

    # --- users: one query for all accounts (startswith on UPN needs no advanced query headers) ---
    $clauses = $Account | ForEach-Object { "startswith(userPrincipalName,'$($_.Name)@')" }
    try {
        $users = @(Invoke-CSGraph ('/users?$select=id,displayName,userPrincipalName,accountEnabled&$filter=' + ($clauses -join ' or ')))
    }
    catch {
        $msg = Format-CSGraphError $_
        foreach ($s in $states) { $s.UserError = $msg }
        return $states
    }

    # --- roles per account ---
    foreach ($s in $states) {
        $s.Users = @($users | Where-Object { $_.userPrincipalName -like "$($s.Name)@*" })
        if ($s.Users.Count -eq 0) { $s.MissingRoles = @($s.Account.Roles) }
        if ($s.Users.Count -ne 1) { continue }
        $s.User = $s.Users[0]

        try {
            $assignments = @(Invoke-CSGraph "/roleManagement/directory/roleAssignments?`$filter=principalId eq '$($s.User.id)'&`$expand=roleDefinition")
        }
        catch { $s.RoleError = Format-CSGraphError $_; continue }

        $s.AssignedRoles = @($assignments | Where-Object directoryScopeId -eq '/' | ForEach-Object {
                $known = $s.Account.Roles | Where-Object Id -eq $_.roleDefinitionId | Select-Object -First 1
                [pscustomobject]@{
                    AssignmentId = $_.id
                    Id           = $_.roleDefinitionId
                    Name         = if ($known) { $known.Name } elseif ($_.roleDefinition.displayName) { $_.roleDefinition.displayName } else { $_.roleDefinitionId }
                }
            })
        $expectedIds = @($s.Account.Roles | ForEach-Object { $_.Id })
        $assignedIds = @($s.AssignedRoles | ForEach-Object { $_.Id })
        $s.MissingRoles = @($s.Account.Roles | Where-Object { $_.Id -notin $assignedIds })
        $s.ExtraRoles   = @($s.AssignedRoles | Where-Object { $_.Id -notin $expectedIds })
    }

    # --- domain: where to create missing accounts, and whether EnforceDomain accounts are on it ---
    $domainStates = @($states | Where-Object { $_.Users.Count -eq 0 -or ($_.Account.EnforceDomain -and $_.User) })
    if ($domainStates.Count -gt 0) {
        try {
            $domains = @(Invoke-CSGraph '/domains?$select=id,isDefault,isInitial,isVerified')
            foreach ($s in $domainStates) {
                $wanted = $s.Account.Domain
                $s.TargetDomain = switch ($wanted) {
                    'Default' { ($domains | Where-Object { $_.isDefault } | Select-Object -First 1).id }
                    'Initial' { ($domains | Where-Object { $_.isInitial } | Select-Object -First 1).id }
                    default   { ($domains | Where-Object { $_.id -eq $wanted -and $_.isVerified } | Select-Object -First 1).id }
                }
                if (-not $s.TargetDomain) { $s.DomainError = "Domain '$wanted' not found (or not verified) in this tenant."; continue }

                if ($s.User -and $s.Account.EnforceDomain) {
                    $current = ($s.User.userPrincipalName -split '@')[-1]
                    $s.OnTargetDomain = if ($wanted -eq 'Initial') { $current -like '*.onmicrosoft.com' } else { $current -eq $s.TargetDomain }
                }
            }
        }
        catch {
            $msg = "Could not read domains: $(Format-CSGraphError $_)"
            foreach ($s in $domainStates) { $s.DomainError = $msg }
        }
    }

    # --- last successful sign-in (signInActivity needs Entra ID P1/P2 in the tenant) ---
    $premiumMissing = $false
    foreach ($s in @($states | Where-Object { $_.User })) {
        if ($premiumMissing) { $s.SignInUnavailable = $true; continue }
        try {
            $activity = (Invoke-CSGraph "/users/$($s.User.id)?`$select=id,signInActivity").signInActivity
            $s.SignInChecked = $true
            if ($activity -and $activity.PSObject.Properties['lastSuccessfulSignInDateTime']) {
                if ($activity.lastSuccessfulSignInDateTime) { $s.LastSignIn = ([datetime]$activity.lastSuccessfulSignInDateTime).ToUniversalTime() }
            }
            elseif ($activity) {
                # Older responses: only "last attempt" timestamps, which include failed sign-ins.
                $latest = @($activity.lastSignInDateTime, $activity.lastNonInteractiveSignInDateTime | Where-Object { $_ } |
                        ForEach-Object { ([datetime]$_).ToUniversalTime() } | Sort-Object -Descending)
                if ($latest) { $s.LastSignIn = $latest[0]; $s.SignInIncludesFailed = $true }
            }
        }
        catch {
            if ("$($_.TargetObject.Code)" -match 'NonPremium') { $premiumMissing = $true; $s.SignInUnavailable = $true }
            else { $s.SignInError = Format-CSGraphError $_ }
        }
    }

    # --- Conditional Access exclusion (policies are tenant-wide: read once) ---
    $caStates = @($states | Where-Object { $_.ExcludeFromConditionalAccess -and ($_.User -or $_.Users.Count -eq 0) })
    if ($caStates.Count -eq 0) { return $states }

    try {
        $policies = @(Invoke-CSGraph '/identity/conditionalAccess/policies')
    }
    catch {
        $msg = Format-CSGraphError $_
        foreach ($s in $caStates) { $s.CAError = $msg }
        return $states
    }

    foreach ($s in $caStates) {
        if (-not $s.User) {
            # Missing account: excluded nowhere yet.
            $s.PoliciesChecked = $policies.Count
            $s.PoliciesNotExcluded = @(foreach ($p in $policies) {
                    [pscustomobject]@{ Id = $p.id; DisplayName = $p.displayName; State = $p.state; ExcludeUsers = @($p.conditions.users.excludeUsers | Where-Object { $_ }) }
                })
            continue
        }
        try {
            $groupIds = @(Invoke-CSGraph "/users/$($s.User.id)/transitiveMemberOf?`$select=id" | ForEach-Object { $_.id })
        }
        catch { $s.CAError = Format-CSGraphError $_; continue }
        $roleIds = @($s.AssignedRoles | ForEach-Object { $_.Id })

        $s.PoliciesChecked = $policies.Count
        $s.PoliciesNotExcluded = @(foreach ($p in $policies) {
                $u             = $p.conditions.users
                $excludeUsers  = @($u.excludeUsers | Where-Object { $_ })
                $excluded = ($s.User.id -in $excludeUsers) -or
                    [bool](@($u.excludeGroups) | Where-Object { $_ -and $_ -in $groupIds }) -or
                    [bool](@($u.excludeRoles) | Where-Object { $_ -and $_ -in $roleIds })
                if (-not $excluded) {
                    [pscustomobject]@{ Id = $p.id; DisplayName = $p.displayName; State = $p.state; ExcludeUsers = $excludeUsers }
                }
            })
    }

    $states
}
