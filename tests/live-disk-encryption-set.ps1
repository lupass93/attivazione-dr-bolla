[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ConfigurationPath,
    [uri]$FunctionProxy
)

. (Join-Path $PSScriptRoot 'LiveTestSupport.ps1')
$configuration = Get-Content -LiteralPath $ConfigurationPath -Raw | ConvertFrom-Json -AsHashtable
$lab = $configuration.lab
$hostSubscription = $configuration.hosting_subscription_id.value
$hostGroup = $configuration.resource_group_name.value
$app = $configuration.function_app_name.value
$appId = $configuration.function_app_id.value
if (-not $app.StartsWith('func-dr-des-') -or -not $lab.run -or $lab.sourceSubscriptionId -eq $lab.targetSubscriptionId -or
    $appId -ne "/subscriptions/$hostSubscription/resourceGroups/$hostGroup/providers/Microsoft.Web/sites/$app") {
    throw 'The test requires an isolated, named DES lab and two distinct workload subscriptions.'
}

function Read-LabAzure {
    param([string[]]$Command)
    $text = az @Command --output json --only-show-errors
    if ($LASTEXITCODE -ne 0) { throw "Lab Azure command failed: $($Command[0..1] -join ' ')." }
    return (($text -join "`n") | ConvertFrom-Json -AsHashtable)
}

foreach ($scope in @(
        @{ subscription = $hostSubscription; group = $hostGroup },
        @{ subscription = $lab.sourceSubscriptionId; group = $lab.sourceResourceGroup },
        @{ subscription = $lab.targetSubscriptionId; group = $lab.targetResourceGroup },
        @{ subscription = $lab.targetSubscriptionId; group = $lab.targetDesResourceGroup })) {
    $account = Read-LabAzure @('account', 'show', '--subscription', $scope.subscription)
    $group = Read-LabAzure @('group', 'show', '--subscription', $scope.subscription, '--name', $scope.group)
    if ($account.tenantId -ne $lab.tenantId -or $account.user.type -ne 'user' -or
        $group.tags.purpose -ne 'dr-des-validation' -or $group.tags.run -ne $lab.run) {
        throw 'Live DES tests are restricted to resource groups tagged for the approved test in the approved tenant.'
    }
}
$site = Read-LabAzure @('resource', 'show', '--subscription', $hostSubscription, '--ids', $appId)
if ($site.properties.publicNetworkAccess -ne 'Disabled' -or
    $configuration.api_url.value -ne "https://$($site.properties.defaultHostName)/api") {
    throw 'The test Function App must be private and its API URL must match the verified Azure hostname.'
}
Initialize-LiveDRTest -ConfigurationPath $ConfigurationPath
$script:LiveRequestProxy = $FunctionProxy

$sourceVm = Read-LabAzure @('vm', 'show', '--subscription', $lab.sourceSubscriptionId, '--resource-group', $lab.sourceResourceGroup, '--name', $lab.sourceVmName)
$sourceDisk = Read-LabAzure @('disk', 'show', '--ids', $sourceVm.storageProfile.osDisk.managedDisk.id)
$sourceDes = Read-LabAzure @('disk-encryption-set', 'show', '--ids', $sourceDisk.encryption.diskEncryptionSetId)
$identityIds = @($sourceDes.identity.userAssignedIdentities.Keys)
Assert-LiveDR ($identityIds.Count -eq 1 -and $sourceDes.activeKey.keyUrl -match '/keys/[^/]+/[^/]+$') 'The lab source DES must have a single UAMI and a versioned key.'
$targetDesId = "/subscriptions/$($lab.targetSubscriptionId)/resourceGroups/$($lab.targetDesResourceGroup)/providers/Microsoft.Compute/diskEncryptionSets/$($lab.targetDesName)"

function Get-LabTargetDES {
    Read-LabAzure @('disk-encryption-set', 'list', '--subscription', $lab.targetSubscriptionId, '--resource-group', $lab.targetDesResourceGroup) |
        Where-Object id -eq $targetDesId
}

Assert-LiveDR ($null -eq (Get-LabTargetDES)) 'The expected target DES must not exist before the test. Do not delete a DES to make the test pass.'
Assert-LiveDR (@(Get-LiveDRWorkloadIds $lab.targetSubscriptionId $lab.targetResourceGroup).Count -eq 0) 'The lab target workload must be empty before the test.'
$unauthorized = Invoke-LiveDRRequest "Get-DRStatus?sessionId=$([guid]::NewGuid())" -Unauthenticated
Assert-LiveDR ($unauthorized.Code -eq 401) 'The private HTTP trigger must still reject unauthenticated callers.'
$start = [datetime]::UtcNow
$sessions = [ordered]@{}
$initialDes = $null

foreach ($scenario in @('PreflightBlocked', 'Create', 'Reuse')) {
    $sessionId = [guid]::NewGuid().ToString('D')
    $csvPath = "dr-tests/des-$scenario-$sessionId.csv"
    $csv = "Criticita,Acronimo,SourceSubscription,SourceResourceGroup,SourceVmName`nSistemico (2h),APP-DES,$($lab.sourceSubscriptionId),$($lab.sourceResourceGroup),$($lab.sourceVmName)"
    if ($scenario -eq 'PreflightBlocked') {
        $csv += "`nSistemico (2h),APP-DES,$($lab.sourceSubscriptionId),$($lab.sourceResourceGroup),vm-deliberately-absent-$($lab.run)"
    }
    $uploaded = $false
    try {
        Write-LiveDRCsv -Content $csv -Path $csvPath
        $uploaded = $true
        $response = Invoke-LiveDRRequest 'Invoke-DRReplication' -Method POST `
            -Body (@{ sessionId = $sessionId; csvBlobPath = $csvPath } | ConvertTo-Json -Compress)
        Assert-LiveDR ($response.Code -eq 202 -and $response.Json.queueConfirmed) "$scenario must be accepted by the queue."
        $state = (Wait-LiveDRSession $sessionId).State
        $stored = Read-LiveDRBlob $configuration.session_container_name.value "sessions/$sessionId/state.json"
        Assert-LiveDR ($stored.sessionId -eq $sessionId -and $stored.status -eq $state.status) "$scenario must persist the result exposed by Get-DRStatus."
        $des = Get-LabTargetDES
        if ($scenario -eq 'PreflightBlocked') {
            Assert-LiveDR ($state.status -eq 'FAILED' -and $state.phase -eq 'Preflight' -and $state.results[0].status -eq 'NOT_STARTED' -and
                $state.results[1].error -match 'ResourceNotFound') 'The missing VM must block all replica work and retain the original Azure error.'
            Assert-LiveDR ($null -eq $des -and @(Get-LiveDRWorkloadIds $lab.targetSubscriptionId $lab.targetResourceGroup).Count -eq 0) 'Preflight must not write a DES or workload resources.'
        } else {
            Assert-LiveDR ($state.status -eq 'SUCCEEDED') "$scenario failed: $($state.results[0].error)"
            Assert-LiveDR ($des.provisioningState -eq 'Succeeded' -and $des.identity.type -eq 'UserAssigned' -and
                @($des.identity.userAssignedIdentities.Keys).Count -eq 1 -and $identityIds[0] -in $des.identity.userAssignedIdentities.Keys -and
                $des.activeKey.keyUrl -ceq $sourceDes.activeKey.keyUrl -and $des.encryptionType -eq $sourceDes.encryptionType -and
                $des.location -eq $sourceDes.location) "$scenario must keep the original key, identity, region and encryption type."
            $disk = Read-LabAzure @('disk', 'show', '--subscription', $lab.targetSubscriptionId, '--resource-group', $lab.targetResourceGroup, '--name', $sourceDisk.name)
            Assert-LiveDR ($disk.encryption.diskEncryptionSetId -eq $targetDesId -and $disk.creationData.sourceResourceId -eq $sourceDisk.id) "The copied disk must reference the exact target DES and the original disk for $scenario."
            if ($scenario -eq 'Create') { $initialDes = $des }
            else {
                Assert-LiveDR ($des.id -eq $initialDes.id -and $des.activeKey.keyUrl -ceq $initialDes.activeKey.keyUrl) 'Reuse must leave the existing DES in place.'
            }
        }
        $sessions[$scenario] = @{ sessionId = $sessionId; status = $state.status }
        Write-Host "PASS: $scenario, session $sessionId."
    } finally {
        if ($uploaded) { Remove-LiveDRCsv $csvPath }
    }
}

$workspace = Read-LabAzure @('monitor', 'log-analytics', 'workspace', 'show', '--subscription', $hostSubscription, '--resource-group', $hostGroup, '--workspace-name', $lab.workspaceName)
$filters = ($sessions.Values | ForEach-Object { "Message contains 'sessionId=$($_.sessionId)'" }) -join ' or '
$query = @"
FunctionAppLogs
| where TimeGenerated >= datetime($($start.ToString('o'))) and _ResourceId =~ '$appId'
| where $filters
| project TimeGenerated, FunctionName, Level, Message
"@
$create = $reuse = $blocked = ''
$createStarted = '\[Prima di iniziare\].*Mi appresto a creare il Disk Encryption Set.*Azione tecnica: Azure PowerShell - New-AzDiskEncryptionSet'
$createSucceeded = '\[Completata\].*Ho creato il Disk Encryption Set.*Azione tecnica: Azure PowerShell - New-AzDiskEncryptionSet'
$deadline = [datetime]::UtcNow.AddMinutes(8)
do {
    $text = az monitor log-analytics query --subscription $hostSubscription --workspace $workspace.customerId `
        --analytics-query $query --output json --only-show-errors 2>&1
    if ($LASTEXITCODE -eq 0) {
        $logs = @(($text -join "`n") | ConvertFrom-Json -AsHashtable)
        $create = ($logs | Where-Object { $_.Message -like "*sessionId=$($sessions.Create.sessionId)*" }).Message -join "`n"
        $reuse = ($logs | Where-Object { $_.Message -like "*sessionId=$($sessions.Reuse.sessionId)*" }).Message -join "`n"
        $blocked = ($logs | Where-Object { $_.Message -like "*sessionId=$($sessions.PreflightBlocked.sessionId)*" }).Message -join "`n"
        if ($create -match $createStarted -and $create -match $createSucceeded -and
            $create -match 'Ho verificato che il nuovo Disk Encryption Set usi la stessa identita' -and
            $reuse -match 'Ho trovato il Disk Encryption Set.*Lo usero senza modificarlo' -and
            $blocked -match 'Ho pianificato la creazione in ripristino; non ho ancora creato risorse' -and
            $blocked -match 'ErrorCode: ResourceNotFound' -and $create -match '\[In corso\].*Sto preparando la verifica dei prerequisiti') {
            break
        }
    } elseif (($text -join "`n") -notmatch 'Failed to resolve table|SemanticError') {
        throw "FunctionAppLogs query failed: $($text -join ' ')"
    }
    Start-Sleep -Seconds 15
} while ([datetime]::UtcNow -lt $deadline)

Assert-LiveDR ($create -match $createStarted -and $create -match $createSucceeded -and
    $create -match 'Ho verificato che il nuovo Disk Encryption Set usi la stessa identita' -and
    $create -match '\[In corso\].*Sto preparando la verifica dei prerequisiti') 'FunctionAppLogs must show the exact cmdlet, correct verb tense and verified creation.'
Assert-LiveDR ($reuse -match 'Ho trovato il Disk Encryption Set.*Lo usero senza modificarlo' -and
    $reuse -notmatch 'Azione tecnica: Azure PowerShell - New-AzDiskEncryptionSet') 'FunctionAppLogs must show reuse without a creation call.'
Assert-LiveDR ($blocked -match 'Ho pianificato la creazione in ripristino; non ho ancora creato risorse' -and
    $blocked -match 'ErrorCode: ResourceNotFound' -and $blocked -notmatch 'Azione tecnica: Azure PowerShell - New-AzDiskEncryptionSet') 'FunctionAppLogs must show preflight planning, the original error and no creation.'

Save-LiveDREvidence -Name "disk-encryption-set-$($lab.run)" -Evidence @{
    sessions = $sessions; targetDes = $targetDesId; sourceDes = $sourceDes.id; functionAppLogsVerified = $true
}
