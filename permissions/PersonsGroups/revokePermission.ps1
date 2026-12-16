#################################################################
# HelloID-Conn-Prov-Target-Simac-Pronto-RevokePermission-PersonsGroup
# PowerShell V2
#################################################################

# Enable TLS1.2
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12

#region functions
function Resolve-Simac-ProntoError {
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [object]
        $ErrorObject
    )
    process {
        $httpErrorObj = [PSCustomObject]@{
            ScriptLineNumber = $ErrorObject.InvocationInfo.ScriptLineNumber
            Line             = $ErrorObject.InvocationInfo.Line
            ErrorDetails     = $ErrorObject.Exception.Message
            FriendlyMessage  = $ErrorObject.Exception.Message
        }
        if (-not [string]::IsNullOrEmpty($ErrorObject.ErrorDetails.Message)) {
            $httpErrorObj.ErrorDetails = $ErrorObject.ErrorDetails.Message
        }
        elseif ($ErrorObject.Exception.GetType().FullName -eq 'System.Net.WebException') {
            if ($null -ne $ErrorObject.Exception.Response) {
                $streamReaderResponse = [System.IO.StreamReader]::new($ErrorObject.Exception.Response.GetResponseStream()).ReadToEnd()
                if (-not [string]::IsNullOrEmpty($streamReaderResponse)) {
                    $httpErrorObj.ErrorDetails = $streamReaderResponse
                }
            }
        }
        try {
            $errorDetailsObject = ($httpErrorObj.ErrorDetails | ConvertFrom-Json)
            $httpErrorObj.FriendlyMessage = $errorDetailsObject.message
        }
        catch {
            $httpErrorObj.FriendlyMessage = $httpErrorObj.ErrorDetails
            Write-Warning $_.Exception.Message
        }
        Write-Output $httpErrorObj
    }
}

function Invoke-ProntoRequest {
    # Retries on 429 Too Many Requests with a fixed wait of 6 seconds; works in PowerShell 5.1 and 7
    [CmdletBinding()]
    param (
        [Parameter(Mandatory)]
        [hashtable]
        $Splat,

        [int]
        $MaxRetries = 4
    )
    for ($try = 1; $try -le $MaxRetries; $try++) {
        try {
            
            $output = Invoke-RestMethod @Splat
            return $output
        }
        catch {
            $statusCode = if ($null -ne $_.Exception.Response) { [int]$_.Exception.Response.StatusCode }
            if ($statusCode -ne 429 -or $try -ge $MaxRetries) { $PSCmdlet.ThrowTerminatingError($_) }
            Write-Warning "Too Many Requests, retry [$try] of [$MaxRetries]"
            Start-Sleep -Seconds 6
        }
    }
}

function Get-AccessToken {
    [CmdletBinding()]
    param ()
    try {
        $splatTokenParams = @{
            Uri     = "$($actionContext.Configuration.BaseUrl)/api/v1/auth/token"
            Method  = 'POST'
            Headers = @{
                'accept' = 'application/json'
            }
            Body    = @{
                username = $actionContext.Configuration.UserName
                password = $actionContext.Configuration.Password
            }
        }

        $token = Invoke-ProntoRequest -Splat $splatTokenParams #-Verbose:$false

        Write-Output $token.token
    }
    catch {
        $PSCmdlet.ThrowTerminatingError($_)
    }
}
#endregion

# Begin
try {
    # Verify if [aRef] has a value
    if ([string]::IsNullOrEmpty($($actionContext.References.Account))) {
        throw 'The account reference could not be found'
    }

    $accessToken = Get-AccessToken
    
    $headers = @{
        Authorization  = "Bearer $($accessToken)"
        'content-type' = 'application/json'
        Accept         = 'application/json'
    }

    Write-Information 'Verifying if a Simac-Pronto account exists'
    $splatGetUserParams = @{
        Uri     = "$($actionContext.Configuration.BaseUrl)/api/v1/persons/$($actionContext.References.Account)"
        Method  = 'GET'
        Headers = $headers
    }
    try {
        $correlatedAccount = (Invoke-ProntoRequest -Splat $splatGetUserParams) | Select-Object -First 1
    }
    catch {
        if ($_.Exception.Response.StatusCode -eq 404) {
            $correlatedAccount = $null
        }
        else {
            throw $_
        }
    }

    if ($null -ne $correlatedAccount) {
        $action = 'RevokePermission'
    }
    else {
        $action = 'NotFound'
    }

    # Process
    switch ($action) {
        'RevokePermission' {
            # Set the UntilTime to current date where the PersonsGroup Id matches the permission reference. To revoke the permission.
            $correlatedAccount.PersonsGroups | Where-Object { $_.Id -eq $actionContext.References.Permission.Reference } | ForEach-Object { $_.UntilTime = (Get-Date).ToString('yyyy-MM-ddT00:00:00') }

            $splatRevokeParams = @{
                Uri     = "$($actionContext.Configuration.BaseUrl)/api/v1/persons/$($actionContext.References.Account)"
                Method  = 'PATCH'
                Headers = $headers
                Body    = (($correlatedAccount | Select-Object -Property PersonsGroups) | ConvertTo-Json)
            }

            if (-not($actionContext.DryRun -eq $true)) {
                Write-Information "Revoking Simac-Pronto permission: [$($actionContext.PermissionDisplayName)] - [$($actionContext.References.Permission.Reference)]"

                $null = Invoke-ProntoRequest -Splat $splatRevokeParams
                
            }
            else {
                Write-Information "[DryRun] Revoke Simac-Pronto permission: [$($actionContext.References.Permission.Reference)], will be executed during enforcement"
            }

            $outputContext.Success = $true
            $outputContext.AuditLogs.Add([PSCustomObject]@{
                    Message = "Revoke permission [$($actionContext.PermissionDisplayName)] from [$($actionContext.References.Account)] was successful. Action initiated by: [$($actionContext.Origin)]"
                    IsError = $false
                })
            break
        }

        'NotFound' {
            Write-Information "Simac-Pronto account: [$($actionContext.References.Account)] could not be found, indicating that it may have been deleted"
            $outputContext.Success = $true
            $outputContext.AuditLogs.Add([PSCustomObject]@{
                    Message = "Simac-Pronto account: [$($actionContext.References.Account)] could not be found, indicating that it may have been deleted. Action initiated by: [$($actionContext.Origin)]"
                    IsError = $false
                })
            break
        }
    }
}
catch {
    $outputContext.success = $false
    $ex = $PSItem
    if ($($ex.Exception.GetType().FullName -eq 'Microsoft.PowerShell.Commands.HttpResponseException') -or
        $($ex.Exception.GetType().FullName -eq 'System.Net.WebException')) {
        $errorObj = Resolve-Simac-ProntoError -ErrorObject $ex
        $auditLogMessage = "Could not revoke Simac-Pronto permission. Error: $($errorObj.FriendlyMessage). Action initiated by: [$($actionContext.Origin)]"
        Write-Warning "Error at Line '$($errorObj.ScriptLineNumber)': $($errorObj.Line). Error: $($errorObj.ErrorDetails)"
    }
    else {
        $auditLogMessage = "Could not revoke Simac-Pronto permission. Error: $($_.Exception.Message). Action initiated by: [$($actionContext.Origin)]"
        Write-Warning "Error at Line '$($ex.InvocationInfo.ScriptLineNumber)': $($ex.InvocationInfo.Line). Error: $($ex.Exception.Message)"
    }
    $outputContext.AuditLogs.Add([PSCustomObject]@{
            Message = $auditLogMessage
            IsError = $true
        })
}