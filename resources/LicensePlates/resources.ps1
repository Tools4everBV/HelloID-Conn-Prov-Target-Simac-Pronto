##########################################################
# HelloID-Conn-Prov-Target-Simac-Pronto-LicensePlates
# PowerShell V2
##########################################################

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
        $token = Invoke-ProntoRequest -Splat $splatTokenParams

        Write-Output $token.token
    }
    catch {
        $PSCmdlet.ThrowTerminatingError($_)
    }
}
#endregion

try {
    Write-Information "Creating [$($resourceContext.SourceData.Count)] resources"
    
    $correlationField = "prontoLicensePlate"
    
    $accessToken = Get-AccessToken

    $headers = @{
        Authorization  = "Bearer $($accessToken)"
        'content-type' = 'application/json'
        Accept         = 'application/json'
    }

    # Retrieve all pages (1000 records per page); follow links.next until it is empty
    $retrievedLicensePlates = [System.Collections.Generic.List[string]]::new()
    $page = 1
    do {
        $splatRetrieveLicensePlatesParams = @{
            Uri     = "$($actionContext.Configuration.BaseUrl)/api/v1/identifications?filter=LicensePlate&page=$page"
            Method  = 'GET'
            Headers = $headers
        }
        $response = Invoke-ProntoRequest -Splat $splatRetrieveLicensePlatesParams
        if ($response.data.Count -gt 0) {
            $retrievedLicensePlates.AddRange([string[]]@($response.data.serialNumber))
        }
        $page++
    } while (-not [string]::IsNullOrEmpty($response.links.next))

    Write-Information ($retrievedLicensePlates | Measure-Object).count

    $resourceData = $resourceContext.SourceData | Where-Object { $null -ne $_.$correlationField -and $_.$correlationField -ne 'FOUTIEF' } | Select-Object * -Unique
    
    $outputContext.Success = $true
    foreach ($resource in $resourceData) {        
        try {
            # If resource does not exist
            if ($resource.$correlationField.trim() -notin $retrievedLicensePlates) {
                # Make sure to test with special characters and if needed; add utf8 encoding.
                if (-not ($actionContext.DryRun -eq $True)) {
                    Write-Information "Create [$($resource.$correlationField)] Simac Pronto resource"
                    
                    $newIdentificationBody = @{
                        Id           = "$($resource.$correlationField.trim())"
                        SerialNumber = "$($resource.$correlationField.trim())"
                        Type         = "LicensePlate"
                        EntryDate    = (Get-Date).ToString('yyyy-MM-dd')
                    } | ConvertTo-Json

                    $splatAddIdentificationParams = @{
                        Uri     = "$($actionContext.Configuration.BaseUrl)/api/v1/identifications"
                        Method  = 'POST'
                        Headers = $headers
                        Body    = $newIdentificationBody
                    }

                    if (-not($actionContext.DryRun -eq $true)) {
                        $responseId = Invoke-ProntoRequest -Splat $splatAddIdentificationParams                
                    } 
                    
                    $outputContext.AuditLogs.Add([PSCustomObject]@{
                            Action  = 'CreateResource'
                            Message = "Created Simac Pronto resource: [$($resource.$correlationField.trim())] for License Plate [$($resource.$correlationField.trim())]"
                            IsError = $false
                        })
                }
                else {                    
                    Write-Information "[DryRun] Create Simac Pronto [$($resource.$correlationField.trim())] resource, will be executed during enforcement"

                    $auditLogMessage = "[DryRun] Create Simac Pronto [$($resource.$correlationField.trim())] resource, will be executed during enforcement"
                    $outputContext.AuditLogs.Add([PSCustomObject]@{
                            Message = $auditLogMessage
                            IsError = $false
                        })
                }                
            }            
        }
        catch {            
            $outputContext.Success = $false
            $ex = $PSItem
            Write-Warning ($ex | ConvertTo-Json)
            if ($($ex.Exception.GetType().FullName -eq 'Microsoft.PowerShell.Commands.HttpResponseException') -or
                $($ex.Exception.GetType().FullName -eq 'System.Net.WebException')) {
                $errorObj = Resolve-Simac-ProntoError -ErrorObject $ex
                $auditLogMessage = "Could not create Simac Pronto resource for [$($resource.$correlationField.trim())]. Error: $($errorObj.FriendlyMessage)"
                Write-Warning "Error at Line '$($errorObj.ScriptLineNumber)': $($errorObj.Line). Error: $($errorObj.ErrorDetails)"
            }
            else {
                $auditLogMessage = "Could not create Simac Pronto resource for [$($resource.$correlationField.trim())]. Error: $($ex.Exception.Message)"
                Write-Warning "Error at Line '$($ex.InvocationInfo.ScriptLineNumber)': $($ex.InvocationInfo.Line). Error: $($ex.Exception.Message)"
            }
            $outputContext.AuditLogs.Add([PSCustomObject]@{
                    Message = $auditLogMessage
                    IsError = $true
                })
        }
    }
}
catch {
    $ex = $PSItem
    if ($($ex.Exception.GetType().FullName -eq 'Microsoft.PowerShell.Commands.HttpResponseException') -or
        $($ex.Exception.GetType().FullName -eq 'System.Net.WebException')) {
        $errorObj = Resolve-Simac-ProntoError -ErrorObject $ex
        Write-Warning "Error at Line '$($errorObj.ScriptLineNumber)': $($errorObj.Line). Error: $($errorObj.ErrorDetails)"
    }
    else {
        Write-Warning "Error at Line '$($ex.InvocationInfo.ScriptLineNumber)': $($ex.InvocationInfo.Line). Error: $($ex.Exception.Message)"
    }
}