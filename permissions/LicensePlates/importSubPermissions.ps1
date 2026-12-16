####################################################################
# HelloID-Conn-Prov-Target-Simac-Pronto-ImportPermissions-LicensePlates
# PowerShell V2
####################################################################

# Enable TLS1.2
[System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12

# Configure, must be the same as the values used in retrieve permissions
$permissionReference = 'LicensePlate'
$permissionDisplayName = 'LicensePlate'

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

try {
    Write-Information 'Starting Simac-Pronto permission entitlement import'

    $accessToken = Get-AccessToken

    $headers = @{
        Authorization  = "Bearer $($accessToken)"
        'content-type' = 'application/json'
        Accept         = 'application/json'
    }

    $pageNumber = 1
    $importedAccounts = @()
    do {
        $splatImportAccountParams = @{
            Uri     = "$($actionContext.Configuration.BaseUrl)/api/v1/persons/?page=$($pageNumber)"
            Method  = 'GET'
            Headers = $headers
        }
        $response = Invoke-ProntoRequest -Splat $splatImportAccountParams

        if ($response.data) {
            $importedAccounts += $response.data | Select-Object -Property Id, Identifications
        }
        $itemsOnPage = $response.meta.to - $response.meta.from + 1
        $pageNumber++
    } while ($itemsOnPage -eq $response.meta.per_page)

    $pageNumber = 1
    do {
        $splatImportPermissionParams = @{
            Uri     = "$($actionContext.Configuration.BaseUrl)/api/v1/identifications?page=$($pageNumber)&filter=LicensePlate"
            Method  = 'GET'
            Headers = $headers
        }
        $response = Invoke-ProntoRequest -Splat $splatImportPermissionParams

        if ($response.data) {
            foreach ($importedPermission in $response.data) {
                # If condition can maybe be removed in a production environment
                if ($null -ne $importedPermission.id) {
                    $accountReferences = [System.Collections.Generic.List[string]]::new()
                    foreach ($account in $importedAccounts) {
                        if ($account.Identifications.id -contains $importedPermission.id) {
                            $accountReferences.Add($account.Id)
                        }
                    }

                    $permission = @{
                        PermissionReference      = @{
                            Reference = $permissionReference
                        }
                        Description              = $permissionDisplayName
                        DisplayName              = $permissionDisplayName
                        AccountReferences        = $null
                        SubPermissionReference   = @{
                            Id = $importedPermission.id
                        }
                        SubPermissionDisplayName = "$($importedPermission.SerialNumber)"
                    }

                    # The code below splits a list of permission members into batches of 100
                    # Each batch is assigned to $permission.AccountReferences and the permission object will be returned to HelloID for each batch
                    # Ensure batching is based on the number of account references to prevent exceeding the maximum limit of 500 account references per batch
                    $batchSize = 500
                    for ($i = 0; $i -lt $accountReferences.Count; $i += $batchSize) {
                        $permission.AccountReferences = $accountReferences[$i..([Math]::Min($i + $batchSize - 1, $accountReferences.Count - 1))]
                        Write-Output $permission
                    }
                }
            }
        }
        $itemsOnPage = $response.meta.to - $response.meta.from + 1
        $pageNumber++
    } while ($itemsOnPage -eq $response.meta.per_page)

    Write-Information 'Simac-Pronto permission entitlement import completed'
}
catch {
    $ex = $PSItem
    if ($($ex.Exception.GetType().FullName -eq 'Microsoft.PowerShell.Commands.HttpResponseException') -or
        $($ex.Exception.GetType().FullName -eq 'System.Net.WebException')) {
        $errorObj = Resolve-Simac-ProntoError -ErrorObject $ex
        Write-Warning "Error at Line '$($errorObj.ScriptLineNumber)': $($errorObj.Line). Error: $($errorObj.ErrorDetails)"
        Write-Error "Could not import Simac-Pronto permission entitlements. Error: $($errorObj.FriendlyMessage)"
    }
    else {
        Write-Warning "Error at Line '$($ex.InvocationInfo.ScriptLineNumber)': $($ex.InvocationInfo.Line). Error: $($ex.Exception.Message)"
        Write-Error "Could not import Simac-Pronto permission entitlements. Error: $($ex.Exception.Message)"
    }
}