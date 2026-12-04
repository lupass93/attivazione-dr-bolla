[CmdletBinding()]
param(
    [string]$ModulePath = (Join-Path (Split-Path $PSScriptRoot -Parent) 'function-app/Modules/DRCore/DRCore.psm1')
)

$ErrorActionPreference = 'Stop'
$ModulePath = (Resolve-Path -LiteralPath $ModulePath).Path
$tokens = $null
$parseErrors = $null
$syntax = [System.Management.Automation.Language.Parser]::ParseFile(
    $ModulePath, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors) { throw ($parseErrors.Message -join '; ') }
$replication = $syntax.Find({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-VMReplication'
}, $true)
if ($null -eq $replication) { throw 'Invoke-VMReplication not found.' }
$snapshotCommands = $replication.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -match '-AzSnapshot'
}, $true)
if ($snapshotCommands.Count -ne 0) { throw 'Replication must not read, create or reuse snapshots.' }

$body = $replication.Body.EndBlock.Statements |
    Where-Object { $_ -is [System.Management.Automation.Language.TryStatementAst] } | Select-Object -First 1
$copyStatements = [System.Collections.Generic.List[string]]::new()
$collect = $false
foreach ($statement in $body.Body.Statements) {
    if ($statement -is [System.Management.Automation.Language.AssignmentStatementAst] -and
        $statement.Left.Extent.Text -eq '$currentStage') {
        if ($statement.Right.Extent.Text -eq "'D'") { break }
        if ($statement.Right.Extent.Text -eq "'B'") { $collect = $true }
    }
    if ($collect) { $copyStatements.Add($statement.Extent.Text) }
}
if ($copyStatements.Count -eq 0) { throw 'Disk-copy stages not found.' }
$copyCode = [scriptblock]::Create($copyStatements -join "`n")
Import-Module $ModulePath -Force
$module = Get-Module DRCore

function Invoke-CopyCase {
    param([string]$Case)
    & $module {
        param($CopyCode, $Case)
        Initialize-DRAudit -FunctionName 'Process-DRSession' -SessionId '00000000-0000-0000-0000-000000000099'
        function Write-Log { param($Message, $Level, $VmName, $Status, $TechnicalAction, $Description) }
        function Upload-StageLog {
            param($VmName, $StageId, $StageDescription, $Failed, $LogStorageAccountName, $LogContainerName, $SessionId)
        }
        function Get-DRPrerequisites {
            param($VmName, $VmResourceGroup, $VnetResourceGroup, $VnetName, $SubnetName, $AsgNames,
                $DesResourceGroup, $LoadBalancerName, $LoadBalancerResourceGroup, $SourcePoolNames, $PoolNameOverride, $DefaultProfile,
                $AsgReferences, $NsgReferences, $LoadBalancerReferences, $NicResourceGroup, $DiskResourceGroup, $BackendPoolNameSuffix)
            if ($Case -eq 'MissingDesAndPrerequisite') { throw 'Required subnet is missing.' }
            @{ Subnet = $null; AsgIds = @() }
        }
        function Set-SubscriptionContext { param($SubscriptionId, $FriendlyName) }
        function Get-AzContext { $script:TargetContext }
        function Invoke-WithRetry { param($Operation, $ScriptBlock); & $ScriptBlock }
        function Get-AzDiskEncryptionSet {
            [CmdletBinding()]
            param($ResourceGroupName, $Name, $DefaultProfile)
            if ($DefaultProfile -eq $script:SourceContext) {
                if ($ResourceGroupName -ne 'rg-security' -or $Name -ne 'des') { throw 'Unexpected source DES lookup.' }
                $script:SourceDesReads++
                if ($Case -eq 'NoSourceIdentity') { $script:SourceDes.Identity.Type = 'SystemAssigned' }
                if ($Case -eq 'UnversionedSourceKey') { $script:SourceDes.ActiveKey.KeyUrl = 'https://test-vault.vault.azure.net/keys/cmk' }
                return $script:SourceDes
            }
            if ($DefaultProfile -ne $script:TargetContext -or $ResourceGroupName -ne 'rg-security-DR' -or $Name -ne 'des-DR') {
                throw 'Target DES must be read by exact group and name with the explicit target profile.'
            }
            $script:TargetDesReads++
            switch ($Case) {
                'TargetDesForbidden' { throw "Access denied.`nErrorCode: AuthorizationFailed`nStatusCode: 403" }
                'MissingTargetDesGroup' { throw "Group not found.`nErrorCode: ResourceGroupNotFound`nStatusCode: 404" }
                'UnexpectedNullDes' { return $null }
                'WrongTargetDesPath' { return $script:SourceDes }
            }
            if ($Case -eq 'DesAppearsBeforeCreate' -and $script:TargetDesReads -eq 1) {
                throw "Disk encryption set not found.`nErrorCode: ResourceNotFound`nStatusCode: 404"
            }
            if (-not $script:TestDes) { throw "Disk encryption set not found.`nErrorCode: ResourceNotFound`nStatusCode: 404" }
            return $script:TestDes
        }
        function New-AzDiskEncryptionSetConfig {
            [CmdletBinding()]
            param($Location, $IdentityType, $UserAssignedIdentity, $SourceVaultId, $KeyUrl, $EncryptionType, $RotationToLatestKeyVersionEnabled)
            return $PSBoundParameters
        }
        function New-AzDiskEncryptionSet {
            [CmdletBinding(SupportsShouldProcess)]
            param($ResourceGroupName, $Name, $InputObject, $DefaultProfile)
            if ($DefaultProfile -ne $script:TargetContext -or $ResourceGroupName -ne 'rg-security-DR' -or $Name -ne 'des-DR') {
                throw 'DES creation must use the exact calculated destination and the explicit target profile.'
            }
            $script:DesWrites.Add($InputObject)
            if ($Case -eq 'CreateDesForbidden') { throw "Cannot assign identity.`nErrorCode: LinkedAuthorizationFailed`nStatusCode: 403" }
            $script:TestDes = [pscustomobject]@{
                Id = $desReference.Id; Location = $InputObject.Location; ProvisioningState = 'Succeeded'
                EncryptionType = $InputObject.EncryptionType
                Identity = [pscustomobject]@{ Type = $InputObject.IdentityType; UserAssignedIdentities = $InputObject.UserAssignedIdentity }
                ActiveKey = [pscustomobject]@{ KeyUrl = $InputObject.KeyUrl }
            }
            if ($Case -eq 'WrongCreatedKey') { $script:TestDes.ActiveKey.KeyUrl += '-other' }
            return $script:TestDes
        }
        function Get-AzDisk {
            [CmdletBinding()]
            param($ResourceGroupName, $DiskName, $DefaultProfile)
            if ($DefaultProfile -ne $script:TargetContext) { throw 'Target reads require the explicit target profile.' }
            $script:ExistingDisks[$DiskName]
        }
        function New-AzDiskConfig {
            [CmdletBinding()]
            param($Location, $CreateOption, $SourceResourceId, $SkuName, $DiskEncryptionSetId,
                $EncryptionType, $Tier, $Zone, $MaxSharesCount, $OptimizedForFrequentAttach)
            [pscustomobject]$PSBoundParameters
        }
        function New-AzDisk {
            [CmdletBinding()]
            param($ResourceGroupName, $DiskName, $Disk, $DefaultProfile)
            if ($DefaultProfile -ne $script:TargetContext) { throw 'Target creation requires the explicit target profile.' }
            [void]$script:CreatedDisks.Add([pscustomobject]@{ Name = $DiskName; Config = $Disk })
            [pscustomobject]@{ Name = $DiskName; Id = "/subscriptions/target/resourceGroups/rg-dr/providers/Microsoft.Compute/disks/$DiskName" }
        }

        $script:SourceContext = [pscustomobject]@{
            Tenant = [pscustomobject]@{ Id = 'tenant' }
            Subscription = [pscustomobject]@{ Id = 'source' }
        }
        $script:TargetContext = [pscustomobject]@{
            Tenant = [pscustomobject]@{ Id = 'tenant' }
            Subscription = [pscustomobject]@{ Id = 'target'; Name = 'target-DR' }
        }
        if ($Case -eq 'DifferentTenant') { $script:TargetContext.Tenant.Id = 'another-tenant' }
        $targetSub = $script:TargetContext.Subscription
        $sourceSub = [pscustomobject]@{ Id = 'source'; TenantId = 'tenant' }
        $sourceDesId = '/subscriptions/source/resourceGroups/rg-security/providers/Microsoft.Compute/diskEncryptionSets/des'
        $sourceIdentityId = '/subscriptions/source/resourceGroups/rg-identity/providers/Microsoft.ManagedIdentity/userAssignedIdentities/des-id'
        $sourceKey = 'https://test-vault.vault.azure.net/keys/cmk/0123456789abcdef0123456789abcdef'
        $desReference = Resolve-DRResourceReference $sourceDesId 'Microsoft.Compute/diskEncryptionSets' $targetSub.Id '-DR' '-DR'
        $script:SourceDes = [pscustomobject]@{
            Id = $sourceDesId; Location = 'italynorth'; ProvisioningState = 'Succeeded'
            EncryptionType = 'EncryptionAtRestWithCustomerKey'; RotationToLatestKeyVersionEnabled = $true
            Identity = [pscustomobject]@{ Type = 'UserAssigned'; UserAssignedIdentities = @{ $sourceIdentityId = @{ ClientId = 'not-a-resource-id' } } }
            ActiveKey = [pscustomobject]@{
                SourceVault = [pscustomobject]@{ Id = '/subscriptions/source/resourceGroups/rg-security/providers/Microsoft.KeyVault/vaults/test-vault' }
                KeyUrl = $sourceKey
            }
        }
        $script:TestDes = [pscustomobject]@{
            Id = $desReference.Id
            Location = 'italynorth'
            EncryptionType = 'EncryptionAtRestWithCustomerKey'
            ProvisioningState = 'Succeeded'
        }
        if ($Case -eq 'MissingDesEncryptionType') { $script:TestDes.EncryptionType = '' }
        if ($Case -eq 'TargetDesNotReady') { $script:TestDes.ProvisioningState = 'Failed' }
        if ($Case -in @('CreateDes', 'MissingDesPreflight', 'MissingDesAndPrerequisite', 'NoSourceIdentity',
                'UnversionedSourceKey', 'CreateDesForbidden', 'WrongCreatedKey')) { $script:TestDes = $null }
        $script:SourceDesReads = 0
        $script:TargetDesReads = 0
        $script:DesWrites = [System.Collections.Generic.List[object]]::new()
        $diskInfos = @(
            foreach ($name in @('os', 'data')) {
                [pscustomobject]@{
                    Name = $name
                    TargetName = $name
                    SourceDiskId = "/subscriptions/source/resourceGroups/rg-source/providers/Microsoft.Compute/disks/$name"
                    SourceLocation = 'ITALYNORTH'
                    SkuName = 'Premium_LRS'
                    EncryptionType = 'EncryptionAtRestWithCustomerKey'
                    Tier = 'P10'
                    Zones = @('1')
                    MaxShares = 1
                    OptimizedForFrequentAttach = $false
                }
            }
        )
        if ($Case -eq 'DifferentRegion') { $diskInfos[1].SourceLocation = 'westeurope' }
        if ($Case -eq 'SourcePlatformKey') { $diskInfos[1].EncryptionType = 'EncryptionAtRestWithPlatformKey' }
        $script:CreatedDisks = [System.Collections.Generic.List[object]]::new()
        $script:ExistingDisks = @{}
        if ($Case -in @('Reuse', 'LegacySnapshot', 'WrongSource', 'WrongDes', 'WrongEncryption', 'WrongSku', 'WrongZone', 'WrongShares', 'WrongLocation', 'FailedDisk', 'Mixed')) {
            foreach ($disk in $diskInfos) {
                $script:ExistingDisks[$disk.Name] = [pscustomobject]@{
                    Name = $disk.Name
                    Id = "/subscriptions/target/resourceGroups/rg-dr/providers/Microsoft.Compute/disks/$($disk.Name)"
                    Location = 'italynorth'
                    ProvisioningState = 'Succeeded'
                    CreationData = [pscustomobject]@{ CreateOption = 'Copy'; SourceResourceId = $disk.SourceDiskId }
                    Sku = [pscustomobject]@{ Name = $disk.SkuName }
                    Encryption = [pscustomobject]@{ DiskEncryptionSetId = $script:TestDes.Id; Type = $disk.EncryptionType }
                    Zones = @($disk.Zones)
                    MaxShares = $disk.MaxShares
                }
            }
            switch ($Case) {
                'LegacySnapshot' { $script:ExistingDisks['os'].CreationData.SourceResourceId = '/subscriptions/target/resourceGroups/rg-dr/providers/Microsoft.Compute/snapshots/snap-os' }
                'WrongSource' { $script:ExistingDisks['os'].CreationData.SourceResourceId = '/subscriptions/source/resourceGroups/rg-source/providers/Microsoft.Compute/disks/other' }
                'WrongDes' { $script:ExistingDisks['os'].Encryption.DiskEncryptionSetId = 'another-des' }
                'WrongEncryption' { $script:ExistingDisks['os'].Encryption.Type = 'EncryptionAtRestWithPlatformKey' }
                'WrongSku' { $script:ExistingDisks['os'].Sku.Name = 'Standard_LRS' }
                'WrongZone' { $script:ExistingDisks['os'].Zones = @('2') }
                'WrongShares' { $script:ExistingDisks['os'].MaxShares = 2 }
                'WrongLocation' { $script:ExistingDisks['os'].Location = 'westeurope' }
                'FailedDisk' { $script:ExistingDisks['os'].ProvisioningState = 'Failed' }
                'Mixed' { $script:ExistingDisks.Remove('data') }
            }
        }
        $SourceVmName = 'vm-test'
        $targetDesName = 'des-DR'
        $targetDesRg = 'rg-security-DR'
        $targetDiskRg = 'rg-dr'
        $targetSnapDiskRg = $targetDiskRg
        $summary = @{
            DisksCreated = [System.Collections.Generic.List[string]]::new()
            DisksReused = [System.Collections.Generic.List[string]]::new()
        }
        $LogStorageAccountName = ''
        $LogContainerName = ''
        $SessionId = '00000000-0000-0000-0000-000000000099'
        $PreflightOnly = $Case -eq 'MissingDesPreflight'
        $srcAsgIds = @()
        $asgReferences = @()
        $nsgReferences = @()
        $loadBalancerReferences = @()
        $targetNicRg = 'rg-dr'
        $srcBackendPoolNames = @()
        $targetVmRg = 'rg-dr'
        $targetVnetRg = 'rg-network-dr'
        $targetVnetName = 'vnet-dr'
        $targetSubnetName = 'workload'
        $targetLbName = $null
        $targetLbRg = 'rg-dr'
        $BackendPoolNameOverride = ''
        $TargetBackendPoolNameSuffix = ''
        $targetDisksByName = @{}
        $result = @{}
        $failure = $null
        $operatorLog = (. {
            try { . $CopyCode }
            catch { $failure = $_.Exception.Message }
        } 3>&1 6>&1) -join "`n"
        [pscustomobject]@{
            Error = $failure
            Created = @($script:CreatedDisks)
            Reused = @($summary.DisksReused)
            CreatedSummary = @($summary.DisksCreated)
            TargetCount = if ($null -ne $targetDisksByName) { $targetDisksByName.Count } else { 0 }
            DesWrites = $script:DesWrites
            SourceDesReads = $script:SourceDesReads
            TargetDesReads = $script:TargetDesReads
            OperatorLog = $operatorLog
            SourceIdentityId = $sourceIdentityId; SourceKey = $sourceKey
        }
    } $copyCode $Case
}

foreach ($case in @('Create', 'Reuse', 'Mixed', 'SourcePlatformKey', 'CreateDes', 'DesAppearsBeforeCreate')) {
    $actual = Invoke-CopyCase $case
    if ($actual.Error) { throw "$case failed: $($actual.Error)" }
    $expectedCreated = switch ($case) { 'Reuse' { 0 }; 'Mixed' { 1 }; default { 2 } }
    if ($actual.Created.Count -ne $expectedCreated -or $actual.Reused.Count -ne (2 - $expectedCreated) -or
        $actual.CreatedSummary.Count -ne $expectedCreated -or $actual.TargetCount -ne 2) {
        throw "$case returned incorrect creation/reuse counts."
    }
    foreach ($created in $actual.Created) {
        if ($created.Config.SourceResourceId -ne "/subscriptions/source/resourceGroups/rg-source/providers/Microsoft.Compute/disks/$($created.Name)" -or
            $created.Config.CreateOption -ne 'Copy' -or $created.Config.EncryptionType -ne 'EncryptionAtRestWithCustomerKey' -or
            $created.Config.DiskEncryptionSetId -notlike '*/diskEncryptionSets/des-DR' -or
            $created.Config.SkuName -ne 'Premium_LRS' -or $created.Config.Tier -ne 'P10' -or
            $created.Config.Zone[0] -ne '1') {
            throw "$case did not preserve the direct source, encryption or disk settings."
        }
    }
    if ($case -eq 'CreateDes') {
        if ($actual.DesWrites.Count -ne 1 -or $actual.SourceDesReads -ne 1 -or $actual.TargetDesReads -ne 3) {
            throw 'An absent DES must be read again before creation and verified afterwards.'
        }
        $config = $actual.DesWrites[0]
        if ($config.IdentityType -ne 'UserAssigned' -or $actual.SourceIdentityId -notin $config.UserAssignedIdentity.Keys -or
            $config.KeyUrl -cne $actual.SourceKey -or $config.ContainsKey('SourceVaultId') -or -not $config.RotationToLatestKeyVersionEnabled -or
            $actual.OperatorLog -notmatch '\[Prima di iniziare\].*Mi appresto a creare il Disk Encryption Set.*New-AzDiskEncryptionSet' -or
            $actual.OperatorLog -notmatch '\[Completata\].*Ho creato il Disk Encryption Set.*New-AzDiskEncryptionSet' -or
            $actual.OperatorLog -notmatch 'Ho verificato che il nuovo Disk Encryption Set usi la stessa identita') {
            throw 'Creation must keep the original identity, versioned key and rotation settings, and truthfully log the Azure operation and its result.'
        }
    } elseif ($case -eq 'DesAppearsBeforeCreate') {
        if ($actual.DesWrites.Count -or $actual.OperatorLog -notmatch 'Ho trovato il Disk Encryption Set al secondo controllo') {
            throw 'A DES found on the recheck must not be overwritten.'
        }
    } elseif ($actual.DesWrites.Count -or $actual.SourceDesReads -or $actual.OperatorLog -notmatch 'Ho trovato il Disk Encryption Set.*Lo usero senza modificarlo') {
        throw 'An existing DES must be reused without write or source DES lookup.'
    }
}

$preflight = Invoke-CopyCase 'MissingDesPreflight'
if ($preflight.Error -or $preflight.DesWrites.Count -or $preflight.Created.Count -or
    $preflight.OperatorLog -notmatch 'Ho pianificato la creazione in ripristino; non ho ancora creato risorse') {
    throw 'Preflight must validate a missing DES without creating any Azure resources.'
}

foreach ($case in @('MissingDesAndPrerequisite', 'NoSourceIdentity', 'UnversionedSourceKey', 'TargetDesForbidden',
        'MissingTargetDesGroup', 'UnexpectedNullDes', 'WrongTargetDesPath', 'TargetDesNotReady', 'CreateDesForbidden', 'WrongCreatedKey')) {
    $actual = Invoke-CopyCase $case
    $expected = switch ($case) {
        'MissingDesAndPrerequisite' { '*Required subnet is missing*' }
        'NoSourceIdentity' { '*exactly one user-assigned managed identity*' }
        'UnversionedSourceKey' { '*no valid versioned Key Vault key URL*' }
        'TargetDesForbidden' { '*AuthorizationFailed*' }
        'MissingTargetDesGroup' { '*ResourceGroupNotFound*' }
        'UnexpectedNullDes' { '*did not report*ResourceNotFound*' }
        'WrongTargetDesPath' { '*did not return the expected resource*' }
        'TargetDesNotReady' { '*is not ready*' }
        'CreateDesForbidden' { '*LinkedAuthorizationFailed*' }
        'WrongCreatedKey' { '*read-back did not confirm*' }
    }
    $expectedWrites = if ($case -in @('CreateDesForbidden', 'WrongCreatedKey')) { 1 } else { 0 }
    if ($actual.Error -notlike $expected -or $actual.DesWrites.Count -ne $expectedWrites -or $actual.Created.Count) {
        throw "$case must block disk creation with the original reason and no unintended DES writes. Observed: $($actual.Error)"
    }
    if ($case -eq 'CreateDesForbidden' -and ($actual.OperatorLog -notmatch 'Non ho potuto creare il Disk Encryption Set.*New-AzDiskEncryptionSet' -or
            $actual.OperatorLog -notmatch '(?m)^ErrorCode: LinkedAuthorizationFailed' -or
            $actual.OperatorLog -match '\[Completata\].*Ho creato il Disk Encryption Set')) {
        throw 'A failed DES creation must show the exact operation and original failure, never a success message.'
    }
}

foreach ($case in @('DifferentTenant', 'DifferentRegion', 'MissingDesEncryptionType', 'LegacySnapshot', 'WrongSource', 'WrongDes', 'WrongEncryption', 'WrongSku', 'WrongZone', 'WrongShares', 'WrongLocation', 'FailedDisk')) {
    $actual = Invoke-CopyCase $case
    $expectedMessage = switch ($case) {
        'DifferentTenant' { '*same Microsoft Entra tenant*' }
        'DifferentRegion' { '*same region*' }
        'MissingDesEncryptionType' { '*supported customer-managed encryption type*' }
        default { '*exists but*' }
    }
    if (-not $actual.Error -or $actual.Error -notlike $expectedMessage -or $actual.Created.Count -ne 0) {
        throw "$case must reject the unsupported copy before creating disks; observed: $($actual.Error)"
    }
}
Write-Host "PASS: 29 direct disk-copy and Disk Encryption Set scenarios, with no snapshot commands or Azure calls."