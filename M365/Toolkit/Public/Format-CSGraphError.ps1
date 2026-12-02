function Format-CSGraphError {
    <#
    .SYNOPSIS
        Turns an Invoke-CSGraph error into a short "403 Authorization_RequestDenied: message" string (falls back to the exception message).

    .EXAMPLE
        try { Invoke-CSGraph '/users' } catch { Format-CSGraphError $_ }
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [Parameter(Mandatory, Position = 0)]
        [System.Management.Automation.ErrorRecord]$ErrorRecord
    )

    $details = $ErrorRecord.TargetObject
    if ($details -is [System.Collections.IDictionary] -and $details.Status) { "$($details.Status) $($details.Code): $($details.Message)" }
    else { $ErrorRecord.Exception.Message }
}
