. (Join-Path $PSScriptRoot 'SessionTestSupport.ps1')
$id = '22222222-2222-4222-8222-222222222222'
$env:TARGET_TLC_RG_SUFFIX = 'dr'
$env:TARGET_BACKEND_POOL_NAME_SUFFIX = '-POOL'
$env:TARGET_NIC_NAME_SUFFIX = ''
Set-TestCsv "Criticita,Acronimo,SourceSubscription,SourceResourceGroup,SourceVmName`nSistemico (2h),APP01,source-a,rg-web,vm-one`nSistemico (2h),APP02,source-b,rg-web,vm-two"
Invoke-TestSubmission @{ sessionId = $id; csvBlobPath = 'vms.csv' } | Out-Null
$env:TARGET_TLC_RG_SUFFIX = '-next'
$env:TARGET_BACKEND_POOL_NAME_SUFFIX = '-changed'
Remove-Item Env:TARGET_NIC_NAME_SUFFIX
Set-TestCsv "Criticita,Acronimo,SourceSubscription,SourceResourceGroup,SourceVmName`nSistemico (2h),APP01,source-a,rg-web,vm-changed"
Invoke-TestWorker $id
$state = (Get-DRSessionState $global:TestClient $id).Value
Assert-Test ($state.status -eq 'SUCCEEDED' -and $state.results.Count -eq 2) 'The worker must execute the persisted CSV snapshot.'
Assert-Test ($global:CoreCalls.Count -eq 4) 'Both preflights must precede both replications.'
Assert-Test ($global:CoreCalls[0].preflight -and $global:CoreCalls[1].preflight -and -not $global:CoreCalls[2].preflight) 'No workload must be created before every preflight passes.'
Assert-Test (@($global:CoreCalls | Where-Object sessionId -ne $id).Count -eq 0) 'All core calls must preserve the client sessionId.'
Assert-Test (@($global:CoreCalls | Where-Object {
    $_.tlcSuffix -ne 'dr' -or $_.poolSuffix -ne '-POOL' -or -not $_.nicSuffixIsExplicit -or $_.nicSuffix -cne ''
}).Count -eq 0) 'Preflight and replica must use the persisted naming settings, including an explicit empty suffix, instead of current app settings.'
Invoke-TestWorker $id 'duplicate-message'
Assert-Test ($global:CoreCalls.Count -eq 4) 'A terminal session must not execute twice.'

$nativeId = '99999999-9999-4999-8999-999999999999'
Invoke-TestSubmission @{ sessionId = $nativeId; csvBlobPath = 'vms.csv' } | Out-Null
Invoke-TestWorker $nativeId -NativePayload
Assert-Test ((Get-DRSessionState $global:TestClient $nativeId).Value.status -eq 'SUCCEEDED') 'The real PowerShell binding may provide an already deserialized hashtable, not JSON text.'

$id2 = '33333333-3333-4333-8333-333333333333'
Set-TestCsv "Criticita,Acronimo,SourceSubscription,SourceResourceGroup,SourceVmName`nSistemico (2h),APP01,source-a,rg-web,vm-one`nSistemico (2h),APP02,source-b,rg-web,vm-two"
Invoke-TestSubmission @{ sessionId = $id2; csvBlobPath = 'vms.csv' } | Out-Null
$preflightError = @"
Operation 'Get-AzDiskEncryptionSet des-test' failed after 1 attempt(s). Error: Resource group 'rg-shared-dr' could not be found.
ErrorCode: ResourceGroupNotFound
ErrorMessage: Resource group 'rg-shared-dr' could not be found.
ErrorTarget:
StatusCode: 404
ReasonPhrase: Not Found
OperationID : dddddddd-dddd-4ddd-8ddd-dddddddddddd
"@
$global:PreflightFailures = @('vm-two')
$global:CoreFailureErrors['vm-two'] = $preflightError
$before = $global:CoreCalls.Count
$preflightFailure = $null
try { Invoke-TestWorker $id2; throw 'Expected preflight failure.' }
catch {
    if ($_.Exception.Message -notlike '*preflight failed*') { throw }
    $preflightFailure = $_.Exception.Message
}
$state = (Get-DRSessionState $global:TestClient $id2).Value
Assert-Test ($state.status -eq 'FAILED' -and $state.phase -eq 'Preflight') 'Preflight failure must be persisted.'
Assert-Test (@($global:CoreCalls | Select-Object -Skip $before | Where-Object preflight -eq $false).Count -eq 0) 'A failed preflight must cause zero workload writes.'
Assert-Test ($state.results[0].status -eq 'NOT_STARTED' -and $state.results[1].error -ceq $preflightError) 'Missing prerequisites must identify the failing VM and keep others not started.'
Assert-Test ($preflightFailure.Contains($preflightError)) 'The preflight exception must preserve the complete multiline Azure error exposed by session status.'
Assert-Test ($preflightFailure.Contains("VM 'vm-two' (source subscription 'source-b', resource group 'rg-web')")) 'The exception must associate the original error with its complete source VM identity.'
$failureAudit = @(Get-DRAuditEntries | ForEach-Object { ($_ -split ' AUDIT ', 2)[1] | ConvertFrom-Json } |
    Where-Object { $_.operation -eq 'Process queued DR session' -and $_.status -eq 'Failed' })
Assert-Test ($failureAudit.Count -eq 1 -and $failureAudit[0].error -ceq $preflightFailure) 'The worker audit and terminating exception must carry the same failure details.'

$multipleId = '55555555-5555-4555-8555-555555555555'
Invoke-TestSubmission @{ sessionId = $multipleId; csvBlobPath = 'vms.csv' } | Out-Null
$global:PreflightFailures = @('vm-one', 'vm-two')
$multipleFailure = $null
try { Invoke-TestWorker $multipleId; throw 'Expected multiple preflight failures.' }
catch {
    if ($_.Exception.Message -notlike '*preflight failed*') { throw }
    $multipleFailure = $_.Exception.Message
}
Assert-Test ($multipleFailure.Contains("VM 'vm-one' (source subscription 'source-a', resource group 'rg-web'): Required ASG is missing.") -and
    $multipleFailure.Contains("VM 'vm-two' (source subscription 'source-b', resource group 'rg-web'): $preflightError")) 'A session exception must retain every failed VM and its own error, not only the first or last failure.'

$replicationId = '66666666-6666-4666-8666-666666666666'
$global:PreflightFailures = @()
$global:ReplicationFailures = @('vm-one')
$replicationError = "Operation 'New-AzDisk disk-test' failed after 5 attempt(s). Error: InternalServerError`nErrorCode: InternalServerError`nStatusCode: 500"
$global:CoreFailureErrors['vm-one'] = "$replicationError`nBearer synthetic-worker-token client_secret=synthetic-worker-secret"
Invoke-TestSubmission @{ sessionId = $replicationId; csvBlobPath = 'vms.csv' } | Out-Null
$replicationFailure = $null
try { Invoke-TestWorker $replicationId; throw 'Expected replication failure.' }
catch {
    if ($_.Exception.Message -notlike '*replication failed*') { throw }
    $replicationFailure = $_.Exception.Message
}
$state = (Get-DRSessionState $global:TestClient $replicationId).Value
Assert-Test ($replicationFailure.Contains($replicationError) -and $replicationFailure.Contains($state.results[0].error)) 'The replication exception must include the complete original error, matching session status.'
Assert-Test ($replicationFailure.Contains("VM 'vm-one' (source subscription 'source-a', resource group 'rg-web')")) 'Replication errors must retain the failing source VM identity.'
Assert-Test (-not $replicationFailure.Contains('synthetic-worker-token') -and -not $replicationFailure.Contains('synthetic-worker-secret')) 'Propagating failure details must preserve credential redaction.'
Assert-Test ($state.status -eq 'FAILED' -and $state.requiresReview -and $state.results[1].status -eq 'SUCCEEDED') 'Detailed exceptions must not prevent independent replications or change terminal failure handling.'

$id3 = '44444444-4444-4444-8444-444444444444'
$global:PreflightFailures = @()
Invoke-TestSubmission @{ sessionId = $id3; csvBlobPath = 'vms.csv' } | Out-Null
Update-DRSessionState $global:TestClient $id3 -Changes @{ status = 'RUNNING'; messageId = 'lost-worker' } | Out-Null
$before = $global:CoreCalls.Count
Invoke-TestWorker $id3 'duplicate-other-message'
Assert-Test ($global:CoreCalls.Count -eq $before) 'A different message must not steal an active session.'
try { Invoke-TestWorker $id3 'lost-worker'; throw 'Expected interruption failure.' }
catch { if ($_.Exception.Message -notlike '*interrupted*') { throw } }
$state = (Get-DRSessionState $global:TestClient $id3).Value
Assert-Test ($state.status -eq 'FAILED' -and $state.requiresReview -and $global:CoreCalls.Count -eq $before) 'An interrupted session must fail closed, not silently replay partial operations.'
Write-Host "PASS: $global:TestCount session worker checks; no Azure calls."
