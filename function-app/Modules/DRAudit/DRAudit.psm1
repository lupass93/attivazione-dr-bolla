Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:Entries = [System.Collections.Generic.List[string]]::new()
$script:Context = @{}

function Initialize-DRAudit {
    param([string]$FunctionName, [string]$SessionId = '')
    $script:Entries.Clear()
    $script:Context = @{
        functionName = $FunctionName; sessionId = $SessionId; vmName = ''
        criticita = ''; acronimo = ''; phase = ''; stage = ''; attempt = 1; runId = [guid]::NewGuid().ToString('D')
    }
}

function Set-DRAuditContext {
    param(
        [string]$SessionId, [string]$VmName, [string]$Criticita, [string]$Acronimo,
        [string]$Phase, [string]$Stage, [int]$Attempt = 1
    )
    foreach ($entry in $PSBoundParameters.GetEnumerator()) { $script:Context[$entry.Key] = $entry.Value }
}

function Get-DRAuditContext { return $script:Context.Clone() }
function Get-DRAuditEntries { return $script:Entries.ToArray() }

function Protect-DRAuditText {
    param([AllowNull()][string]$Text)
    if ($null -eq $Text) { return '' }
    $safe = $Text -replace '(?i)\bBearer\s+[A-Za-z0-9._~+/=-]+', 'Bearer [REDACTED]'
    $safe = $safe -replace '(?i)(AccountKey|SharedAccessSignature|access_token|client_secret|password|x-functions-key|sig|token)\s*[:=]\s*(?:"[^"]*"|''[^'']*''|[^;\s,"''<>}]+)', '$1=[REDACTED]'
    return ($safe -replace '(https?://[^\s?"<>]+)\?[^\s"<>]*', '$1?[REDACTED]')
}

function Get-DRAuditProperty {
    param([AllowNull()][object]$Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) { return $Object[$Name] }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -ne $property) { return $property.Value }
    return $null
}

function New-DRAuditActionMessages {
    param(
        [Parameter(Mandatory)][string]$Infinitive,
        [Parameter(Mandatory)][string]$PastParticiple,
        [Parameter(Mandatory)][string]$Complement
    )
    return @{
        Started = "Mi appresto a $Infinitive $Complement"
        Succeeded = "Ho $PastParticiple $Complement"
        Failed = "Non ho potuto $Infinitive $Complement"
    }
}

function Format-DRAuditOperatorMessage {
    param([System.Collections.IDictionary]$Event)
    $outcome = switch ($Event.status) {
        'Started'    { 'Prima di iniziare' }
        'InProgress' { 'In corso' }
        'Succeeded'  { 'Completata' }
        'Failed'     { 'Non riuscita' }
        'NotFound'   { 'Risorsa non trovata' }
        'NotApplied' { 'Scrittura non applicata' }
        'Retry'      { 'Nuovo tentativo previsto' }
        'Observed'   { 'Registrata' }
        'Skipped'    { 'Non eseguita' }
        'Warning'    { 'Attenzione' }
    }
    $httpStatus = Get-DRAuditProperty $Event.details 'httpStatus'
    $requestId = Get-DRAuditProperty $Event.details 'requestId'
    $errorCode = Get-DRAuditProperty $Event.details 'errorCode'
    $phase = switch ($Event.phase) {
        'Preflight'   { 'Verifica dei prerequisiti (Preflight)' }
        'Replication' { 'Replica' }
        default { $_ }
    }
    $parts = @(
        "[$outcome] $($Event.functionName): $($Event.description)"
        "Azione tecnica: $($Event.technicalAction)"
        if ($Event.vmName) { "VM: $($Event.vmName)" }
        if ($Event.acronimo) { "Acronimo: $($Event.acronimo)" }
        if ($Event.criticita) { "Criticita: $($Event.criticita)" }
        if ($phase) { "Fase: $phase" }
        if ($Event.stage) { "Stage: $($Event.stage)" }
        if ($Event.resourceGroup) { "Resource Group: $($Event.resourceGroup)" }
        if ($Event.resourceId) { "Risorsa: $($Event.resourceId)" }
        if ($Event.plane -eq 'Identity' -and $Event.identityClientId) { "Client ID della Managed Identity: $($Event.identityClientId)" }
        if ($httpStatus) { "Stato HTTP: $httpStatus" }
        if ($errorCode) { "Codice errore Azure: $errorCode" }
        if ($requestId) { "ID richiesta Azure: $requestId" }
        if ($Event.durationMs -gt 0) { "Durata: $($Event.durationMs) ms" }
        if ($Event.attempt -gt 1 -or $Event.status -eq 'Retry') { "Tentativo: $($Event.attempt)" }
        if ($Event.sessionId) { "sessionId=$($Event.sessionId)" }
        if ($Event.runId) { "runId=$($Event.runId)" }
    )
    $message = Protect-DRAuditText ($parts -join ' | ')
    if ($Event.error) { $message += "`nCausa: $($Event.error)" }
    return $message
}

function Write-DRAuditEvent {
    param(
        [Parameter(Mandatory)][string]$Operation,
        [Parameter(Mandatory)][string]$Description, [string]$TechnicalAction = $Operation,
        [ValidateSet('Control', 'Data', 'Identity', 'Workflow')][string]$Plane = 'Workflow',
        [ValidateSet('Started', 'InProgress', 'Succeeded', 'Failed', 'NotFound', 'NotApplied', 'Retry', 'Observed', 'Skipped', 'Warning')][string]$Status = 'Observed',
        [string]$ResourceId = '', [string]$SubscriptionId = '', [string]$ResourceGroup = '',
        [string]$IdentityClientId = '', [double]$DurationMs = 0, [int]$Attempt = 0,
        [string]$ErrorMessage = '', [AllowNull()][object]$Details,
        [ValidateSet('Both', 'AuditOnly', 'TelemetryOnly')][string]$Destination = 'Both'
    )
    if ($ResourceId -match '^/subscriptions/([^/]+)(?:/resourceGroups/([^/]+))?') {
        if (-not $SubscriptionId) { $SubscriptionId = $Matches[1] }
        if (-not $ResourceGroup -and $Matches.ContainsKey(2)) { $ResourceGroup = $Matches[2] }
    }
    if ($Attempt -eq 0) { $Attempt = if ($script:Context.ContainsKey('attempt')) { [int]$script:Context.attempt } else { 1 } }
    $event = [ordered]@{
        timestamp = [datetime]::UtcNow.ToString('o'); operation = $Operation; plane = $Plane; status = $Status
        technicalAction = (Protect-DRAuditText $TechnicalAction); description = (Protect-DRAuditText $Description)
        sessionId = [string]$script:Context['sessionId']; vmName = [string]$script:Context['vmName']
        criticita = [string]$script:Context['criticita']; acronimo = [string]$script:Context['acronimo']
        functionName = [string]$script:Context['functionName']; runId = [string]$script:Context['runId']
        phase = [string]$script:Context['phase']; stage = [string]$script:Context['stage']
        subscriptionId = $SubscriptionId; resourceGroup = $ResourceGroup; resourceId = (Protect-DRAuditText $ResourceId)
        identityClientId = $IdentityClientId; durationMs = [math]::Round($DurationMs, 2)
        attempt = $Attempt; error = $(if ($ErrorMessage) { Protect-DRAuditText $ErrorMessage } else { $null }); details = $Details
    }
    if ($Destination -ne 'TelemetryOnly') {
        $json = Protect-DRAuditText ($event | ConvertTo-Json -Depth 25 -Compress)
        $prefix = "$($event.timestamp) [$(if ($Status -eq 'Failed') { 'ERROR' } elseif ($Status -in @('Retry', 'Warning')) { 'WARN' } else { 'INFO' })]"
        $prefix += " [$($event.vmName)] [sessionId=$($event.sessionId)] [Criticita=$($event.criticita)] [Acronimo=$($event.acronimo)]"
        $script:Entries.Add("$(Protect-DRAuditText $prefix) AUDIT $json")
    }
    if ($Destination -eq 'AuditOnly') { return }
    $message = Format-DRAuditOperatorMessage $event
    if ($Status -in @('Failed', 'Retry', 'Warning')) { Write-Warning $message -WarningAction Continue }
    else { Write-Host $message }
}

function Invoke-DRAzureOperation {
    param(
        [Parameter(Mandatory)][string]$Operation, [Parameter(Mandatory)][scriptblock]$ScriptBlock,
        [Parameter(Mandatory)][hashtable]$Messages, [string]$TechnicalAction = $Operation,
        [string]$ResourceId = '', [AllowNull()][object]$Profile,
        [ValidateSet('Control', 'Data', 'Identity')][string]$Plane = 'Control',
        [string]$IdentityClientId = '', [string]$SubscriptionId = '', [string]$ResourceGroup = '',
        [switch]$AllowNotFound, [string]$NotFoundErrorCode, [switch]$StorageHttpResponse
    )
    if (-not $SubscriptionId) { $SubscriptionId = [string](Get-DRAuditProperty (Get-DRAuditProperty $Profile 'Subscription') 'Id') }
    if (-not $IdentityClientId) { $IdentityClientId = [string](Get-DRAuditProperty (Get-DRAuditProperty $Profile 'Account') 'Id') }
    $metadata = @{
        Operation = $Operation; Plane = $Plane; ResourceId = $ResourceId
        TechnicalAction = $TechnicalAction
        SubscriptionId = $SubscriptionId; ResourceGroup = $ResourceGroup; IdentityClientId = $IdentityClientId
    }
    Write-DRAuditEvent @metadata -Status Started -Description $Messages.Started
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $result = & $ScriptBlock
        if ($null -eq $result -and $NotFoundErrorCode) {
            throw "Operation '$Operation' returned no resource and did not report '$NotFoundErrorCode'."
        }
        $status = if ($AllowNotFound -and $null -eq $result) { 'NotFound' } else { 'Succeeded' }
        $details = $null
        if ($StorageHttpResponse) {
            $httpStatus = [int]$result.StatusCode
            $details = @{
                httpStatus = $httpStatus
                requestId = [string]$result.Headers['x-ms-request-id']; errorCode = [string]$result.Headers['x-ms-error-code']
            }
            Write-DRAuditEvent @metadata -Operation "$Operation response" -Description 'Ho registrato la risposta ricevuta da Azure Storage.' `
                -Details $details -Destination AuditOnly
            $status = switch ($httpStatus) {
                404 { 'NotFound' }
                { $_ -in @(409, 412) } { 'NotApplied' }
                default { 'Succeeded' }
            }
        }
        $description = if ($status -eq 'Succeeded') { $Messages.Succeeded } else { $Messages.Failed }
        Write-DRAuditEvent @metadata -Status $status -Description $description -DurationMs $watch.Elapsed.TotalMilliseconds -Details $details
        return $result
    }
    catch {
        $exception = $_.Exception
        $response = Get-DRAuditProperty $exception 'Response'
        $statusCode = Get-DRAuditProperty $response 'StatusCode'
        $notFound = if ($NotFoundErrorCode) {
            $code = Get-DRAuditProperty (Get-DRAuditProperty $exception 'Body') 'Code'
            if (-not $code -and $exception.Message -match '(?im)^ErrorCode[ \t]*:[ \t]*(\w+)[ \t]*\r?$') { $code = $Matches[1] }
            $code -eq $NotFoundErrorCode -and ($null -eq $statusCode -or $statusCode -eq 404)
        } else {
            $statusCode -eq 404 -or
                ($null -eq $statusCode -and $exception.Message -match '(?im)^\s*ErrorCode\s*:\s*(ResourceNotFound|ResourceGroupNotFound)\s*$')
        }
        if ($AllowNotFound -and $notFound) {
            Write-DRAuditEvent @metadata -Status NotFound -Description ($Messages['NotFound'] ?? $Messages.Failed) `
                -DurationMs $watch.Elapsed.TotalMilliseconds -ErrorMessage $exception.Message
            return $null
        }
        Write-DRAuditEvent @metadata -Status Failed -Description $Messages.Failed `
            -DurationMs $watch.Elapsed.TotalMilliseconds -ErrorMessage $exception.Message
        throw
    }
    finally { $watch.Stop() }
}

Export-ModuleMember -Function Initialize-DRAudit, Set-DRAuditContext, Get-DRAuditContext, Get-DRAuditEntries, `
    Protect-DRAuditText, New-DRAuditActionMessages, Write-DRAuditEvent, Invoke-DRAzureOperation
