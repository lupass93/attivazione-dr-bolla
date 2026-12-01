$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $root 'function-app/Modules/DRAudit/DRAudit.psm1') -Force
Initialize-DRAudit -FunctionName 'AuditTest' -SessionId 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
Set-DRAuditContext -VmName 'vm-one' -Criticita 'Sistemico (2h)' -Acronimo 'APP01'
$profile = [pscustomobject]@{ Subscription = @{ Id = 'target' }; Account = @{ Id = 'identity-target' } }
$resource = '/subscriptions/target/resourceGroups/compute-DR/providers/Microsoft.Compute/disks/os'
$result = Invoke-DRAzureOperation -Operation 'New-AzDisk' `
    -Messages (New-DRAuditActionMessages 'creare' 'creato' 'la copia del disco nella destinazione di ripristino.') `
    -ResourceId $resource -Profile $profile -ScriptBlock {
    [pscustomobject]@{ Id = $resource }
}
if ($result.Id -ne $resource) { throw 'Audit must preserve the operation return value.' }
$events = @(Get-DRAuditEntries | ForEach-Object { ($_ -split ' AUDIT ', 2)[1] | ConvertFrom-Json -AsHashtable })
if ($events.Count -ne 2 -or $events[0].status -ne 'Started' -or $events[1].status -ne 'Succeeded' -or
    $events[0].description -cne 'Mi appresto a creare la copia del disco nella destinazione di ripristino.' -or
    $events[1].description -cne 'Ho creato la copia del disco nella destinazione di ripristino.' -or
    $events[1].identityClientId -ne 'identity-target' -or $events[1].resourceGroup -ne 'compute-DR' -or
    $events[1].subscriptionId -ne 'target' -or $events[1].vmName -ne 'vm-one' -or $events[1].durationMs -lt 0 -or
    $events[1].criticita -ne 'Sistemico (2h)' -or $events[1].acronimo -ne 'APP01') {
    throw 'Each action needs start/outcome, timing, complete scope, identity and customer context.'
}
$failure = $null
$failureLog = (. {
    try {
        Invoke-DRAzureOperation -Operation 'Storage POST' `
            -Messages (New-DRAuditActionMessages 'inviare' 'inviato' 'la richiesta alla coda di attivazione.') `
            -TechnicalAction 'Azure Queue Storage - Put Message (HTTP POST)' -Plane Data `
            -ResourceId 'https://storage.queue.core.windows.net/dr-activation/messages?sig=secret-signature' `
            -Profile $profile -ScriptBlock { throw "Authorization denied.`nErrorCode: AuthorizationFailure`nBearer secret-bearer AccountKey=secret-account-key; sig=secret-signature" }
    } catch { $failure = $_ }
} 3>&1 6>&1) -join "`n"
if (-not $failure) { throw 'The original operation failure must propagate.' }
if ($failureLog -notmatch '\[Non riuscita\].*Non ho potuto inviare la richiesta alla coda.*Put Message' -or
    $failureLog -match '\[Completata\].*Put Message' -or
    -not $failureLog.Contains("Causa: Authorization denied.`nErrorCode: AuthorizationFailure") -or $failureLog.Contains(' AUDIT ')) {
    throw 'The operator must see the failed action, purpose and original multiline cause without embedded audit JSON.'
}
$text = (Get-DRAuditEntries) -join "`n"
foreach ($secret in @('secret-bearer', 'secret-account-key', 'secret-signature')) {
    if ($text.Contains($secret) -or $failureLog.Contains($secret)) { throw "The logs leaked a credential: $secret" }
}
$last = (($text -split "`n")[-1] -split ' AUDIT ', 2)[1] | ConvertFrom-Json
if ($last.status -ne 'Failed' -or $last.plane -ne 'Data' -or -not $last.error) { throw 'Data-plane failures need a sanitized diagnostic.' }
$diskMessages = New-DRAuditActionMessages 'leggere' 'letto' 'la configurazione del disco.'
$null = Invoke-DRAzureOperation -Operation 'Get-AzDisk' -Messages $diskMessages `
    -ResourceId $resource -Profile $profile -AllowNotFound -ScriptBlock { $null }
$last = ((@(Get-DRAuditEntries)[-1]) -split ' AUDIT ', 2)[1] | ConvertFrom-Json
if ($last.status -ne 'NotFound') { throw 'An absent optional target is not a successful resource read.' }
$null = Invoke-DRAzureOperation -Operation 'Get-AzDisk' -Messages $diskMessages `
    -ResourceId $resource -Profile $profile -AllowNotFound -ScriptBlock { throw "Disk not found.`nErrorCode: ResourceNotFound" }
$last = ((@(Get-DRAuditEntries)[-1]) -split ' AUDIT ', 2)[1] | ConvertFrom-Json
if ($last.status -ne 'NotFound' -or $last.description -notlike 'Non ho potuto leggere*') {
    throw 'An Azure not-found exception must preserve optional resource lookup and the default operator text.'
}
Write-DRAuditEvent -Operation 'Sanitize quoted errors' -Description 'Non ho potuto completare la prova di autorizzazione.' `
    -Status Failed -ErrorMessage 'password="two secret words" client_secret=''quoted secret value'''
$last = ((@(Get-DRAuditEntries)[-1]) -split ' AUDIT ', 2)[1] | ConvertFrom-Json
if ($last.error.Contains('two secret words') -or $last.error.Contains('quoted secret value')) { throw 'Quoted credentials must be redacted before JSON serialization.' }
$rejected = $false
try {
    Invoke-DRAzureOperation -Operation 'Get-AzDisk' -Messages $diskMessages `
        -ResourceId $resource -Profile $profile -AllowNotFound `
        -ScriptBlock { throw "AuthorizationFailed for resource 'ResourceNotFound-disk404'; HTTP 403.`nErrorCode: AuthorizationFailed" } | Out-Null
} catch { $rejected = $true }
if (-not $rejected) { throw 'Authorization failures must never be treated as an absent resource.' }
Import-Module (Join-Path $root 'function-app/Modules/DRCore/DRCore.psm1') -Force
& (Get-Module DRCore) {
    $script:AuditAttempts = 0
    $value = Invoke-WithRetry -Operation 'Test-Retry' -MaxAttempts 2 -InitialDelaySeconds 0 -ScriptBlock {
        Invoke-DRAzureOperation -Operation 'Test-Retry' `
            -Messages (New-DRAuditActionMessages 'verificare' 'verificato' 'la configurazione del Resource Group di ripristino.') `
            -ResourceId '/subscriptions/target/resourceGroups/compute-DR' `
            -IdentityClientId identity-target -ScriptBlock {
                $script:AuditAttempts++
                if ($script:AuditAttempts -eq 1) { throw '429 TooManyRequests' }
                'done'
            }
    }
    if ($value -ne 'done' -or $script:AuditAttempts -ne 2) { throw 'Tracing must preserve the bounded retry behavior.' }
    function Get-AzDiskEncryptionSet {
        [CmdletBinding()]param($ResourceGroupName, $Name, $DefaultProfile)
        throw "Resource group '$ResourceGroupName' could not be found.`nErrorCode: ResourceGroupNotFound"
    }
    $desLog = (& {
        try {
            Invoke-DRControlOperation 'Get-AzDiskEncryptionSet' @{
                Name = 'des-test'; ResourceGroupName = 'rg-shared-dr'; DefaultProfile = $profile
            }
        }
        catch {
            if ($_.Exception.Message -notlike '*ResourceGroupNotFound*') { throw }
        }
    } 3>&1 6>&1) -join "`n"
    if ($desLog -notmatch '\[Non riuscita\].*verificare cifratura e regione.*Get-AzDiskEncryptionSet.*rg-shared-dr.*des-test' -or
        $desLog -notmatch 'ErrorCode: ResourceGroupNotFound') {
        throw 'Disk encryption errors must explain the purpose of the Azure command and identify the target and original error.'
    }
}
$events = @(Get-DRAuditEntries | ForEach-Object { ($_ -split ' AUDIT ', 2)[1] | ConvertFrom-Json })
if (@($events | Where-Object { $_.operation -eq 'Test-Retry' -and $_.status -eq 'Started' }).Count -ne 2 -or
    @($events | Where-Object { $_.operation -eq 'Test-Retry' -and $_.status -eq 'Succeeded' -and $_.attempt -eq 2 }).Count -ne 1 -or
    @($events | Where-Object { $_.status -eq 'Retry' -and $_.description -like 'Ho ricevuto un errore*prima di riprovare*' }).Count -ne 1) {
    throw 'Each actual Azure retry needs its own timed, numbered audit outcome.'
}
Import-Module (Join-Path $root 'function-app/Modules/DRSessions/DRSessions.psm1') -Force
& (Get-Module DRSessions) {
    $sessionId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
    Initialize-DRAudit -FunctionName 'Get-DRStatus' -SessionId $sessionId
    $env:SOURCE_IDENTITY_CLIENT_ID = 'identity-storage'
    $env:HOSTING_SUBSCRIPTION_ID = 'hosting'
    $env:LOG_CONTAINER_NAME = 'dr-logs'
    $script:CapturedHeaders = $null
    $script:CapturedWriteBody = ''
    $script:StorageStatusCode = 200
    function Get-AzAccessToken {
        [CmdletBinding()]param($ResourceUrl, $DefaultProfile)
        @{ Token = (ConvertTo-SecureString 'never-log-this-access-token' -AsPlainText -Force) }
    }
    function Invoke-WebRequest {
        [CmdletBinding()]param($Method, $Uri, $Headers, $TimeoutSec, $SkipHttpErrorCheck, $Body, $ContentType)
        $script:CapturedHeaders = $Headers
        if ($Method -eq 'PUT') { $script:CapturedWriteBody = [System.Text.Encoding]::UTF8.GetString($Body) }
        [pscustomobject]@{ StatusCode = $script:StorageStatusCode; Content = '{}'; Headers = @{ 'x-ms-request-id' = 'request-evidence' } }
    }
    $client = @{
        BlobEndpoint = 'https://storage.blob.core.windows.net'; Container = 'dr-sessions'
        Profile = @{}; ResourceId = '/subscriptions/hosting/resourceGroups/storage-rg/providers/Microsoft.Storage/storageAccounts/storage'
    }
    $readLog = (Get-DRSessionState $client $sessionId 6>&1 | Where-Object { $_ -is [System.Management.Automation.InformationRecord] }) -join "`n"
    if ($script:CapturedHeaders.ContainsKey('Authorization')) { throw 'Storage authorization must be removed after the request.' }
    $script:StorageStatusCode = 201
    Set-DRAuditContext -VmName 'previous-vm' -Stage B
    $auditLog = (Save-DRSessionAudit $client 6>&1) -join "`n"
    $runId = (Get-DRAuditContext).runId
    if ($readLog -notmatch '\[Completata\] Get-DRStatus: Ho letto lo stato salvato.*Get Blob \(HTTP GET\).*state\.json' -or
        $auditLog -notmatch '\[Prima di iniziare\] Get-DRStatus: Mi appresto a salvare il file di audit.*Put Blob \(HTTP PUT\).*dr-logs/' -or
        $auditLog -notmatch '\[Completata\] Get-DRStatus: Ho salvato il file di audit.*Put Blob \(HTTP PUT\).*dr-logs/.*Stato HTTP: 201' -or
        $auditLog -match '\[In corso\].*Put Blob' -or
        -not $auditLog.Contains("sessionId=$sessionId | runId=$runId") -or
        ($readLog + $auditLog) -cmatch ' AUDIT \{|never-log-this-access-token|\[Criticita=\]|\[Acronimo=\]|Ho registrato la risposta ricevuta' -or
        $auditLog.Contains('previous-vm')) {
        throw "Expected separate operator purposes, stable correlation, no embedded JSON and no stale VM context.`nRead logs:`n$readLog`nUpload logs:`n$auditLog"
    }
    $text = $script:CapturedWriteBody
    if ($text.Contains('never-log-this-access-token')) { throw 'Obtaining a SecureString token must never write the token to the audit.' }
    $events = @($text -split "`n" | ForEach-Object { ($_ -split ' AUDIT ', 2)[1] | ConvertFrom-Json })
    $read = @($events | Where-Object { $_.operation -eq 'Storage GET' -and $_.status -eq 'Succeeded' })[-1]
    if ($read.runId -ne $runId -or $read.subscriptionId -ne 'hosting' -or
        $read.resourceGroup -ne 'storage-rg' -or $read.identityClientId -ne 'identity-storage' -or
        @($events | Where-Object { $_.operation -eq 'Storage GET response' -and $_.details.requestId -eq 'request-evidence' }).Count -ne 1) {
        throw 'The saved audit must retain the existing record format, Azure scope, correlation, identity and request ID.'
    }

    $writeLog = (Write-DRSessionState $client $sessionId @{ schemaVersion = 1 } -ETag 'version-1' 6>&1) -join "`n"
    if ($writeLog -notmatch '\[Completata\].*Ho salvato avanzamento ed esiti della sessione.*Put Blob \(HTTP PUT\).*state\.json') {
        throw 'A PUT to state.json must be distinguishable from a PUT that only saves the audit file.'
    }
    $script:StorageStatusCode = 412
    $conflict = @(Write-DRSessionState $client $sessionId @{ schemaVersion = 1 } -ETag 'version-1' 6>&1)
    if ($conflict[-1] -ne $false -or ($conflict -join "`n") -notmatch '\[Scrittura non applicata\].*Non ho potuto salvare.*Put Blob.*state\.json.*Stato HTTP: 412' -or
        ($conflict -join "`n") -match '\[Completata\].*Put Blob') {
        throw 'A conditional write rejected by Azure must remain a false result and must not be announced as completed.'
    }
    $script:StorageStatusCode = 404
    $missing = @(Get-DRSessionState $client $sessionId 6>&1)
    if (@($missing | Where-Object { $null -ne $_ -and $_ -isnot [System.Management.Automation.InformationRecord] }).Count -ne 0 -or
        ($missing -join "`n") -notmatch '\[Risorsa non trovata\].*Non ho potuto leggere.*Get Blob.*state\.json.*Stato HTTP: 404') {
        throw 'A missing state document must be logged as absent and retain the existing null result.'
    }
}
foreach ($source in Get-ChildItem (Join-Path $root 'function-app') -Recurse -File -Include '*.ps1', '*.psm1' |
        Where-Object { $_.FullName -notmatch '[\\/]Modules[\\/](?!DR)' }) {
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($source.FullName, [ref]$null, [ref]$parseErrors)
    if ($parseErrors.Count -gt 0) { throw ($parseErrors.Message -join '; ') }
    $emitters = $ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
            $node.GetCommandName() -in @('Write-Host', 'Write-Warning', 'Write-Error', 'Write-Information',
                'Write-Output', 'Write-Verbose', 'Write-Debug', 'Write-Progress', 'Write-Log')
    }, $true)
    foreach ($emitter in $emitters) {
        if ($emitter.GetCommandName() -eq 'Write-Log') {
            $parameters = @($emitter.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } |
                ForEach-Object ParameterName)
            if ('ArchiveOnly' -in $parameters -or ('TechnicalAction' -in $parameters -and 'Description' -in $parameters)) { continue }
        } elseif ($source.Name -eq 'DRAudit.psm1') { continue }
        throw "The application log at $($emitter.Extent.File):$($emitter.Extent.StartLineNumber) must use the shared formatter with an action and description."
    }
}
Write-Host 'PASS: operator messages and structured Azure audit, outcomes, correlation, preserved results and redaction; no Azure calls.'
