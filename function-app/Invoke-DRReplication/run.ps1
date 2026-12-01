using namespace System.Net

param($Request, $TriggerMetadata)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'Modules/DRSessions/DRSessions.psm1') -ErrorAction Stop
Initialize-DRAudit -FunctionName 'Invoke-DRReplication'
$client = $null

try {
    try {
        $body = if ($Request.Body -is [string]) { $Request.Body | ConvertFrom-Json -AsHashtable -ErrorAction Stop } else { $Request.Body }
    }
    catch { Stop-DRRequest 400 'The request body must be a JSON object.' }
    if ($body -isnot [System.Collections.IDictionary]) { Stop-DRRequest 400 'The request body must be a JSON object.' }
    if (@($body.Keys | Where-Object { $_ -notin @('sessionId', 'csvBlobPath') }).Count -gt 0) {
        Stop-DRRequest 400 'Only sessionId and csvBlobPath are supported request parameters.'
    }
    $sessionId = ConvertTo-DRSessionId ([string]$body.sessionId)
    Set-DRAuditContext -SessionId $sessionId
    if ($body.csvBlobPath -isnot [string] -or [string]::IsNullOrWhiteSpace($body.csvBlobPath)) {
        Stop-DRRequest 400 'csvBlobPath is required and must be a string.'
    }
    $client = New-DRStorageClient
    $csv = Read-DRCsvRequest $client ([string]$body.csvBlobPath)
    $previous = Register-DRSession $client $sessionId ([string]$body.csvBlobPath) $csv
    $state = Submit-DRSession $client $sessionId
    $statusUrl = "/api/Get-DRStatus?sessionId=$sessionId"
    $code = if ($previous.status -in @('SUCCEEDED', 'FAILED')) { [HttpStatusCode]::OK } else { [HttpStatusCode]::Accepted }
    $response = Get-DRSessionResponse $state
    $response['statusUrl'] = $statusUrl
    Push-OutputBinding -Name Response -Value ([HttpResponseContext]@{
        StatusCode = $code
        Headers = @{ 'Content-Type' = 'application/json'; Location = $statusUrl; 'Retry-After' = '5' }
        Body = ($response | ConvertTo-Json -Depth 20)
    })
    $description = if ($code -eq [HttpStatusCode]::Accepted) {
        'Ho preso in carico la richiesta. L''esito del ripristino non e ancora confermato. Usare Get-DRStatus per seguirne l''avanzamento.'
    } else { 'Ho preparato la risposta con l''esito gia registrato, senza avviare una nuova replica.' }
    Write-DRAuditEvent -Operation 'Submit DR session' -Status Succeeded -Description $description `
        -TechnicalAction "Invoke-DRReplication - risposta della richiesta di ripristino (HTTP $([int]$code))"
}
catch {
    Write-DRAuditEvent -Operation 'Submit DR session' -Status Failed -ErrorMessage $_.Exception.Message `
        -TechnicalAction 'Invoke-DRReplication - validazione, registrazione e accodamento della richiesta' `
        -Description 'Non ho potuto completare la presa in carico della richiesta di ripristino.'
    $code = if ($_.Exception.Data.Contains('HttpStatusCode')) { [int]$_.Exception.Data['HttpStatusCode'] } else { 503 }
    $message = if ($_.Exception.Data.Contains('HttpStatusCode')) { $_.Exception.Message } else { 'DR submission is unavailable. Consult the Function logs and retry the same sessionId.' }
    Push-OutputBinding -Name Response -Value ([HttpResponseContext]@{
        StatusCode = $code
        Headers = @{ 'Content-Type' = 'application/json' }
        Body = (@{ error = $message } | ConvertTo-Json)
    })
}
finally {
    if ($null -ne $client) { Save-DRSessionAudit $client }
}
