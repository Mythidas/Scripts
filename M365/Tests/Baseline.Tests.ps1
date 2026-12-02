BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Toolkit/CSToolkit.psd1') -Force
    $script:GA = '62e90394-69f5-4237-9190-012177145e10'
    $script:GR = 'f2ef992c-3afb-46b9-b7cf-a126ee74c451'
    $script:accounts = @(
        [pscustomobject]@{ Name = 'csadmin'; Roles = @([pscustomobject]@{ Name = 'Global Administrator'; Id = $GA }); ExcludeFromConditionalAccess = $false; Severity = 'Medium' }
        [pscustomobject]@{ Name = 'cstech'; Roles = @([pscustomobject]@{ Name = 'Global Reader'; Id = $GR }); ExcludeFromConditionalAccess = $false; Severity = 'Medium' }
        [pscustomobject]@{ Name = 'csbreakglass'; Roles = @([pscustomobject]@{ Name = 'Global Administrator'; Id = $GA }); ExcludeFromConditionalAccess = $true; Severity = 'High' }
    )
    function script:Policy($id, $users) { [pscustomobject]@{ id = $id; displayName = $id; state = 'enabled'; conditions = [pscustomobject]@{ users = [pscustomobject]$users } } }
}

Describe 'Get-CSBaseline' {
    It 'loads the shipped baseline and resolves role template IDs' {
        $b = Get-CSBaseline
        $b.Accounts.Name | Should -Be @('csadmin', 'cstech', 'csbreakglass')
        ($b.Accounts | Where-Object Name -eq 'csbreakglass').ExcludeFromConditionalAccess | Should -BeTrue
        ($b.Accounts | Where-Object Name -eq 'csadmin').Roles.Id | Should -Be $GA
    }
    It 'filters by account and rejects unknown names' {
        (Get-CSBaseline -AccountName cstech).Accounts.Name | Should -Be 'cstech'
        { Get-CSBaseline -AccountName nope } | Should -Throw '*Not in the baseline*'
    }
    It 'defaults DisplayName and Domain, and rejects a bad Domain' {
        $file = Join-Path $TestDrive 'domain.psd1'
        "@{ Accounts = @(@{ Name = 'x' }); RoleTemplates = @{} }" | Set-Content $file
        $a = (Get-CSBaseline -Path $file).Accounts
        $a.DisplayName | Should -Be 'x'
        $a.Domain | Should -Be 'Default'
        "@{ Accounts = @(@{ Name = 'x'; Domain = 'not a domain' }); RoleTemplates = @{} }" | Set-Content $file
        { Get-CSBaseline -Path $file } | Should -Throw '*Domain*'
    }
    It 'rejects a role that has no template ID' {
        $file = Join-Path $TestDrive 'bad.psd1'
        "@{ Accounts = @(@{ Name = 'x'; Roles = @('Made Up Role') }); RoleTemplates = @{} }" | Set-Content $file
        { Get-CSBaseline -Path $file } | Should -Throw '*Made Up Role*'
    }
}

Describe 'Get-CSAccountBaselineState' {
    BeforeAll {
        Set-CSContext -Tenant ([pscustomobject]@{ TenantId = 't1'; DisplayName = 'T1' }) -Token ([pscustomobject]@{ AccessToken = 'x'; ExpiresOn = (Get-Date).AddHours(1) })
    }
    BeforeEach {
        Mock -ModuleName CSToolkit Invoke-CSGraph {
            switch -Wildcard ($Uri) {
                '/users?*' {
                    [pscustomobject]@{ id = 'u-admin'; userPrincipalName = 'csadmin@a.com'; accountEnabled = $true }
                    [pscustomobject]@{ id = 'u-tech1'; userPrincipalName = 'cstech@a.com'; accountEnabled = $true }
                    [pscustomobject]@{ id = 'u-tech2'; userPrincipalName = 'cstech@b.com'; accountEnabled = $true }
                    [pscustomobject]@{ id = 'u-bg'; userPrincipalName = 'csbreakglass@a.com'; accountEnabled = $true }
                }
                "*principalId eq 'u-admin'*" {
                    [pscustomobject]@{ id = 'a1'; roleDefinitionId = $GA; directoryScopeId = '/' }
                    [pscustomobject]@{ id = 'a2'; roleDefinitionId = 'other'; directoryScopeId = '/'; roleDefinition = @{ displayName = 'Exchange Administrator' } }
                    [pscustomobject]@{ id = 'a3'; roleDefinitionId = 'scoped'; directoryScopeId = '/administrativeUnits/1' }
                }
                "*principalId eq 'u-bg'*" { }
                '/identity/conditionalAccess/policies' {
                    Policy 'direct' @{ excludeUsers = @('u-bg') }
                    Policy 'group' @{ excludeGroups = @('g1') }
                    Policy 'none' @{ includeUsers = @('All') }
                }
                '/users/u-bg/transitiveMemberOf*' { [pscustomobject]@{ id = 'g1' } }
            }
        }
    }

    It 'reports missing and extra directory-wide roles, ignoring scoped assignments' {
        $admin = Get-CSAccountBaselineState -Account $accounts | Where-Object Name -eq 'csadmin'
        $admin.MissingRoles | Should -BeNullOrEmpty
        $admin.ExtraRoles.Name | Should -Be 'Exchange Administrator'
        $admin.ExtraRoles.AssignmentId | Should -Be 'a2'
    }
    It 'does not evaluate roles for duplicate accounts' {
        $tech = Get-CSAccountBaselineState -Account $accounts | Where-Object Name -eq 'cstech'
        $tech.Users.Count | Should -Be 2
        $tech.User | Should -BeNullOrEmpty
        Should -Invoke -ModuleName CSToolkit Invoke-CSGraph -Times 0 -ParameterFilter { $Uri -like '*u-tech*' }
    }
    It 'counts direct and group exclusions and lists the rest' {
        $bg = Get-CSAccountBaselineState -Account $accounts | Where-Object Name -eq 'csbreakglass'
        $bg.MissingRoles.Name | Should -Be 'Global Administrator'
        $bg.PoliciesChecked | Should -Be 3
        $bg.PoliciesNotExcluded.Id | Should -Be 'none'
    }
    It 'treats a missing account as needing every role and every policy exclusion' {
        Mock -ModuleName CSToolkit Invoke-CSGraph {
            [pscustomobject]@{ id = 'u-admin'; userPrincipalName = 'csadmin@a.com'; accountEnabled = $true }
        } -ParameterFilter { $Uri -like '/users?*' }
        $bg = Get-CSAccountBaselineState -Account $accounts | Where-Object Name -eq 'csbreakglass'
        $bg.User | Should -BeNullOrEmpty
        $bg.MissingRoles.Name | Should -Be 'Global Administrator'
        $bg.PoliciesNotExcluded.Id | Should -Be @('direct', 'group', 'none')
        ($bg.PoliciesNotExcluded | Where-Object Id -eq 'direct').ExcludeUsers | Should -Be 'u-bg'
    }
    It 'flags an EnforceDomain account that is not on its domain, and resolves where to create missing ones' {
        $bgAccount = $accounts[2].PSObject.Copy()
        $bgAccount | Add-Member Domain 'Initial'; $bgAccount | Add-Member EnforceDomain $true
        $admin = $accounts[0].PSObject.Copy(); $admin | Add-Member Domain 'Default'
        Mock -ModuleName CSToolkit Invoke-CSGraph {
            [pscustomobject]@{ id = 'a.com'; isDefault = $true; isInitial = $false; isVerified = $true }
            [pscustomobject]@{ id = 'a.onmicrosoft.com'; isDefault = $false; isInitial = $true; isVerified = $true }
        } -ParameterFilter { $Uri -like '/domains*' }
        Mock -ModuleName CSToolkit Invoke-CSGraph {
            [pscustomobject]@{ id = 'u-bg'; userPrincipalName = 'csbreakglass@a.com'; accountEnabled = $true }
        } -ParameterFilter { $Uri -like '/users?*' }

        $admin2, $bg = Get-CSAccountBaselineState -Account $admin, $bgAccount
        $bg.TargetDomain | Should -Be 'a.onmicrosoft.com'
        $bg.OnTargetDomain | Should -BeFalse
        $admin2.User | Should -BeNullOrEmpty
        $admin2.TargetDomain | Should -Be 'a.com'
        $admin2.OnTargetDomain | Should -BeNullOrEmpty
    }
    It 'accepts any onmicrosoft.com domain for Initial' {
        $bgAccount = $accounts[2].PSObject.Copy()
        $bgAccount | Add-Member Domain 'Initial'; $bgAccount | Add-Member EnforceDomain $true
        Mock -ModuleName CSToolkit Invoke-CSGraph {
            [pscustomobject]@{ id = 'a.onmicrosoft.com'; isDefault = $false; isInitial = $true; isVerified = $true }
        } -ParameterFilter { $Uri -like '/domains*' }
        Mock -ModuleName CSToolkit Invoke-CSGraph {
            [pscustomobject]@{ id = 'u-bg'; userPrincipalName = 'csbreakglass@other.onmicrosoft.com'; accountEnabled = $true }
        } -ParameterFilter { $Uri -like '/users?*' }
        (Get-CSAccountBaselineState -Account $bgAccount).OnTargetDomain | Should -BeTrue
    }
    It 'reads the last successful sign-in, and $null for never' {
        Mock -ModuleName CSToolkit Invoke-CSGraph {
            [pscustomobject]@{ id = 'u-admin'; signInActivity = [pscustomobject]@{ lastSignInDateTime = '2026-11-29T08:00:00Z'; lastSuccessfulSignInDateTime = '2026-11-20T08:00:00Z' } }
        } -ParameterFilter { $Uri -like '/users/u-admin`?*signInActivity*' }
        Mock -ModuleName CSToolkit Invoke-CSGraph {
            [pscustomobject]@{ id = 'u-bg'; signInActivity = $null }
        } -ParameterFilter { $Uri -like '/users/u-bg`?*signInActivity*' }
        $states = Get-CSAccountBaselineState -Account $accounts
        $admin = $states | Where-Object Name -eq 'csadmin'
        $admin.LastSignIn | Should -Be ([datetime]::new(2026, 11, 20, 8, 0, 0, [DateTimeKind]::Utc))
        $admin.SignInIncludesFailed | Should -BeFalse
        ($states | Where-Object Name -eq 'csbreakglass').LastSignIn | Should -BeNullOrEmpty
        ($states | Where-Object Name -eq 'csbreakglass').SignInChecked | Should -BeTrue
    }
    It 'falls back to last attempt and says so when lastSuccessfulSignInDateTime is absent' {
        Mock -ModuleName CSToolkit Invoke-CSGraph {
            [pscustomobject]@{ id = 'u-admin'; signInActivity = [pscustomobject]@{ lastSignInDateTime = '2026-11-01T08:00:00Z'; lastNonInteractiveSignInDateTime = '2026-11-05T08:00:00Z' } }
        } -ParameterFilter { $Uri -like '/users/u-admin`?*signInActivity*' }
        $admin = Get-CSAccountBaselineState -Account $accounts | Where-Object Name -eq 'csadmin'
        $admin.LastSignIn.Day | Should -Be 5
        $admin.SignInIncludesFailed | Should -BeTrue
    }
    It 'marks sign-in unavailable on a tenant without Entra ID P1, and stops asking' {
        Mock -ModuleName CSToolkit Invoke-CSGraph {
            throw [System.Management.Automation.ErrorRecord]::new([Exception]::new('premium'), 'CSGraph.Forbidden', 'NotSpecified',
                @{ Status = 403; Code = 'Authentication_RequestFromNonPremiumTenantOrB2CTenant'; Message = 'not premium' })
        } -ParameterFilter { $Uri -like '*signInActivity*' }
        $states = Get-CSAccountBaselineState -Account $accounts
        ($states | Where-Object User).SignInUnavailable | Should -Be @($true, $true)
        @($states | Where-Object SignInError) | Should -BeNullOrEmpty
        Should -Invoke -ModuleName CSToolkit Invoke-CSGraph -Times 1 -Exactly -ParameterFilter { $Uri -like '*signInActivity*' }
    }
    It 'is not fooled by -WhatIf' {
        $WhatIfPreference = $true
        $bg = Get-CSAccountBaselineState -Account $accounts | Where-Object Name -eq 'csbreakglass'
        $bg.PoliciesNotExcluded.Id | Should -Be 'none'
    }
    It 'records a read error instead of throwing' {
        Mock -ModuleName CSToolkit Invoke-CSGraph { throw 'denied' } -ParameterFilter { $Uri -like '/users?*' }
        $states = Get-CSAccountBaselineState -Account $accounts
        $states.UserError | Should -Be @('denied', 'denied', 'denied')
    }
}
