# Tenant baseline used by Test-TenantHealth.ps1 (checks) and Repair-TenantHealth.ps1 (fixes).
# Both scripts read this file, so changing it here changes what is checked AND what gets fixed.
@{
    # Standard accounts every tenant must have. Name = the UPN prefix (the part before @), matched on any tenant domain.
    #   DisplayName                  Display name used when the repair script creates the account. Default: Name.
    #   Domain                       Domain the account is created on when missing: Default (the tenant's default domain), Initial
    #                                (<tenant>.onmicrosoft.com) or a verified domain name. Default: Default. Existing accounts on
    #                                any domain are accepted.
    #   EnforceDomain                The account must be ON that domain: Test-TenantHealth warns (DOM-<NAME>) when it is elsewhere and
    #                                Repair-TenantHealth -FixAccountDomain renames it. For Initial, any *.onmicrosoft.com domain passes.
    #   SignInMaxAgeDays             Every account must have signed in successfully at least once (SIGNIN-<NAME>). With this set, the last
    #                                successful sign-in must also be within this many days (e.g. break-glass: test it every 90 days).
    #   PasswordNeverExpires         Created with password expiry disabled (recommended for break-glass accounts).
    #   Roles                        Entra roles the account must hold as active, directory-wide assignments. Names must be keys in RoleTemplates.
    #                                Any other directory role the account holds is reported as extra (Warn); the repair script only removes
    #                                extra roles when run with -RemoveExtraRoles.
    #   ExcludeFromConditionalAccess The account must be excluded from every Conditional Access policy (directly, or via an excluded group/role).
    #   Severity                     Severity of this account's results (Info | Low | Medium | High | Critical). Default Medium.
    Accounts = @(
        @{
            Name        = 'csadmin'
            DisplayName = 'CS Admin'
            Roles       = @('Global Administrator')
        }
        @{
            Name        = 'cstech'
            DisplayName = 'CS Tech'
            Roles       = @('Microsoft Entra Joined Device Local Administrator', 'SharePoint Administrator', 'Global Reader')
        }
        @{
            Name                         = 'csbreakglass'
            DisplayName                  = 'CS Breakglass'
            Domain                       = 'Initial'
            EnforceDomain                = $true
            Roles                        = @('Global Administrator')
            ExcludeFromConditionalAccess = $true
            PasswordNeverExpires         = $true
            SignInMaxAgeDays             = 90
            Severity                     = 'High'
        }
    )

    # Built-in Entra role template IDs - identical in every tenant. Add a role here before using it above.
    # Reference: https://learn.microsoft.com/entra/identity/role-based-access-control/permissions-reference
    RoleTemplates = @{
        'Global Administrator'                              = '62e90394-69f5-4237-9190-012177145e10'
        'Global Reader'                                     = 'f2ef992c-3afb-46b9-b7cf-a126ee74c451'
        'SharePoint Administrator'                          = 'f28a1f50-f6e7-4571-818b-6a12f2af6b6c'
        'Microsoft Entra Joined Device Local Administrator' = '9f06204d-73c1-4d4c-880a-6edb90606fd8'
    }
}
