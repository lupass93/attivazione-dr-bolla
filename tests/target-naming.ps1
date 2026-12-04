$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $root 'function-app/Modules/DRCore/DRCore.psm1') -Force

& (Get-Module DRCore) {
    $env:SOURCE_IDENTITY_CLIENT_ID = 'identity-source'
    $env:TARGET_IDENTITY_CLIENT_ID = 'identity-target'
    $env:HOSTING_SUBSCRIPTION_ID = '00000000-0000-0000-0000-000000000010'
    $tenantId = '00000000-0000-0000-0000-000000000001'
    $source = [pscustomobject]@{ Name = 'site'; Id = $env:HOSTING_SUBSCRIPTION_ID; TenantId = $tenantId; State = 'Enabled' }
    $target = [pscustomobject]@{ Name = 'site-DR'; Id = '00000000-0000-0000-0000-000000000011'; TenantId = $tenantId; State = 'Enabled' }
    $src = "/subscriptions/$($source.Id)/resourceGroups"
    $dst = "/subscriptions/$($target.Id)/resourceGroups"
    $nicId = "$src/adapters/providers/Microsoft.Network/networkInterfaces/adapter"
    $vnetId = "$src/network/providers/Microsoft.Network/virtualNetworks/vnet"
    $asgId = "$src/policies/providers/Microsoft.Network/applicationSecurityGroups/app"
    $nsgId = "$src/filters/providers/Microsoft.Network/networkSecurityGroups/filter"
    $lbId = "$src/traffic/providers/Microsoft.Network/loadBalancers/lb"
    $desId = "$src/keys/providers/Microsoft.Compute/diskEncryptionSets/des"
    $osId = "$src/workload/providers/Microsoft.Compute/disks/os"
    $dataId = "$src/workload/providers/Microsoft.Compute/disks/os-data"
    $disk = @{
        Location = 'italynorth'; Zones = @(); Sku = @{ Name = 'StandardSSD_LRS' }
        Encryption = [pscustomobject]@{ DiskEncryptionSetId = $desId; Type = 'EncryptionAtRestWithCustomerKey' }
    }
    $sourceReads = @{
        'Get-AzVM/workload/vm' = [pscustomobject]@{
            Name = 'vm'; Id = "$src/workload/providers/Microsoft.Compute/virtualMachines/vm"; Tags = @{}
            NetworkProfile = @{ NetworkInterfaces = @(@{ Id = $nicId; Primary = $true }) }
            HardwareProfile = @{ VmSize = 'Standard_D2s_v5' }
            StorageProfile = @{
                OsDisk = @{ ManagedDisk = @{ Id = $osId }; OsType = 'Linux'; Caching = 'ReadWrite' }
                DataDisks = @(@{ Name = 'os-data'; ManagedDisk = @{ Id = $dataId }; Lun = 0; Caching = 'None' })
            }
        }
        'Get-AzNetworkInterface/adapters/adapter' = [pscustomobject]@{
            Id = $nicId; NetworkSecurityGroup = @{ Id = $nsgId }
            IpConfigurations = @([pscustomobject]@{
                Name = 'primary'; Primary = $true; PrivateIpAddress = '10.0.0.4'; PrivateIpAllocationMethod = 'Static'
                Subnet = @{ Id = "$vnetId/subnets/workload" }; ApplicationSecurityGroups = @(@{ Id = $asgId })
                LoadBalancerBackendAddressPools = @(@{ Id = "$lbId/backendAddressPools/web" })
            })
        }
        'Get-AzVirtualNetwork/network/vnet' = [pscustomobject]@{
            Id = $vnetId; Subnets = @([pscustomobject]@{ Name = 'workload'; Id = "$vnetId/subnets/workload" })
        }
        'Get-AzDisk/workload/os' = [pscustomobject]($disk + @{ Name = 'os'; Id = $osId })
        'Get-AzDisk/workload/os-data' = [pscustomobject]($disk + @{ Name = 'os-data'; Id = $dataId })
    }

    function Disable-AzContextAutosave { param($Scope) }
    function Set-SubscriptionContext { param($SubscriptionId, $FriendlyName, [switch]$Source) }
    function Get-AzContext { $script:TargetContext }
    function Invoke-DRControlOperation {
        param($Command, $Parameters, $IdentityClientId, $ResourceId, [switch]$AllowNotFound)
        if ($Command -eq 'Connect-AzAccount') {
            $subscription = if ($IdentityClientId -eq $env:SOURCE_IDENTITY_CLIENT_ID) { $source } else { $target }
            return @{ Context = [pscustomobject]@{ Subscription = $subscription; Tenant = @{ Id = $tenantId }; Account = @{ Id = $IdentityClientId } } }
        }
        if ($Command -eq 'Get-AzSubscription') { return $Parameters.DefaultProfile.Subscription }
        $group = if ($Command -eq 'Get-AzResourceGroup') { $Parameters.Name } else { $Parameters['ResourceGroupName'] }
        $name = if ($Command -eq 'New-AzVM') { $Parameters.VM.Name } else { $Parameters['Name'] ?? $Parameters['DiskName'] }
        $isSource = $Parameters.DefaultProfile.Subscription.Id -eq $source.Id
        $items = if ($isSource) { $sourceReads } else { $targetReads }
        $calls.Add("$Command/$group/$name")
        if ($Command -eq 'Get-AzResourceGroup' -and -not $isSource -and $group -in $groups) { return @{ Name = $group } }
        if ($Command -eq 'Set-AzNetworkInterface' -and -not $isSource -and $Parameters.NetworkInterface.Id -eq $targetNicId) {
            $writes.Add($Command)
            return $Parameters.NetworkInterface
        }
        $key = "$Command/$group/$name"
        if ($Command -like 'New-Az*' -and -not $isSource) {
            $readKey = $key -replace '^New-', 'Get-'
            if (-not $items.ContainsKey($readKey) -or $items[$readKey]) { throw "Unexpected or duplicate write: $key." }
            $writes.Add($Command)
            $items[$readKey] = switch ($Command) {
                'New-AzDisk' {
                    [pscustomobject]@{
                        Name = $name; Id = "$dst/$group/providers/Microsoft.Compute/disks/$name"; ProvisioningState = 'Succeeded'
                        Location = $Parameters.Disk.Location; Sku = @{ Name = $Parameters.Disk.SkuName }
                        CreationData = @{ SourceResourceId = $Parameters.Disk.SourceResourceId }
                        Encryption = [pscustomobject]@{ DiskEncryptionSetId = $Parameters.Disk.DiskEncryptionSetId; Type = $Parameters.Disk.EncryptionType }
                        Zones = @(); MaxShares = 0
                    }
                }
                'New-AzNetworkInterface' {
                    [pscustomobject]@{ Id = $targetNicId; IpConfigurations = $Parameters.IpConfiguration; NsgId = $Parameters.NetworkSecurityGroupId }
                }
                'New-AzVM' { $Parameters.VM }
                default { throw "Unexpected write: $key." }
            }
            return $items[$readKey]
        }
        if ($items.ContainsKey($key) -and ($null -ne $items[$key] -or $AllowNotFound)) { return $items[$key] }
        throw "Unexpected Azure read: $key."
    }
    function New-AzDiskConfig {
        [CmdletBinding()]param($Location, $CreateOption, $SourceResourceId, $SkuName, $DiskEncryptionSetId, $EncryptionType)
        return [hashtable]$PSBoundParameters
    }
    function New-AzNetworkInterfaceIpConfig {
        [CmdletBinding()]param($Name, $SubnetId, $PrivateIpAddress, $Primary, $ApplicationSecurityGroupId)
        [pscustomobject]@{
            Name = $Name; Subnet = @{ Id = $SubnetId }; PrivateIpAddress = $PrivateIpAddress; PrivateIpAllocationMethod = 'Static'
            ApplicationSecurityGroups = @($ApplicationSecurityGroupId | ForEach-Object { @{ Id = $_ } })
            LoadBalancerBackendAddressPools = @()
        }
    }
    function New-AzVMConfig {
        [CmdletBinding()]param($VMName, $VMSize)
        [pscustomobject]@{ Name = $VMName; HardwareProfile = @{ VmSize = $VMSize }; NetworkProfile = @{}; StorageProfile = @{ DataDisks = @() } }
    }
    function Add-AzVMNetworkInterface {
        [CmdletBinding()]param($VM, $Id, [switch]$Primary)
        $VM.NetworkProfile.NetworkInterfaces = @(@{ Id = $Id })
        return $VM
    }
    function Set-AzVMOSDisk {
        [CmdletBinding()]param($VM, $Name, $ManagedDiskId, $CreateOption, [switch]$Linux, $Caching)
        $VM.StorageProfile.OsDisk = @{ Name = $Name; ManagedDisk = @{ Id = $ManagedDiskId } }
        return $VM
    }
    function Add-AzVMDataDisk {
        [CmdletBinding()]param($VM, $Name, $ManagedDiskId, $Lun, $Caching, $CreateOption)
        $VM.StorageProfile.DataDisks += @{ Name = $Name; Lun = $Lun; ManagedDisk = @{ Id = $ManagedDiskId } }
        return $VM
    }
    function Set-AzVMBootDiagnostic { [CmdletBinding()]param($VM, [switch]$Enable, $ResourceGroupName); return $VM }
    function Upload-StageLog { param($VmName, $StageId, $StageDescription, $Failed, $LogStorageAccountName, $LogContainerName, $SessionId) }

    foreach ($case in @('ExistingPlan', 'TlcPlan', 'SharedTlc')) {
        Initialize-DRAudit -FunctionName 'TargetNamingTest'
        $parameters = @{
            SourceSubscription = $source.Id; SourceResourceGroup = 'workload'; SourceVmName = 'vm'
            SessionId = [guid]::NewGuid(); TargetSubscriptionSuffix = '-DR'; TargetResourceGroupSuffix = '-INFRA'
            TargetVnetNameSuffix = '-NET'; TargetDesNameSuffix = '-CRYPT'; TargetDesRgSuffix = '-KEYS'; TargetAsgNameSuffix = '-APP'
        }
        $expected = if ($case -eq 'ExistingPlan') {
            $parameters.TargetVnetRgSuffix = '-NETWORK'
            $parameters.TargetLbRgSuffix = '-TRAFFIC'
            $parameters.TargetLbNameSuffix = '-LB'
            @{
                VmGroup = 'workload-INFRA'; DiskGroup = 'workload-INFRA'; NicGroup = 'adapters-INFRA'
                VnetGroup = 'network-NETWORK'; AsgGroup = 'policies-NETWORK'; NsgGroup = 'filters-NETWORK'; LbGroup = 'traffic-TRAFFIC'
                Vm = 'vm'; Os = 'os'; Data = 'os-data'; Nic = 'vm-nic'; Subnet = 'workload'
                Nsg = 'filter-NET'; Lb = 'lb-LB'; Pool = 'web'; Ip = 'primary'
            }
        } else {
            $parameters += @{
                TargetTlcRgSuffix = 'dr'; TargetVmRgSuffix = '-VMRG'; TargetDiskRgSuffix = '-DISKRG'
                TargetAsgRgSuffix = '-ASGRG'; TargetNsgRgSuffix = ''; TargetNsgNameSuffix = '-NSG'
                TargetVmNameSuffix = '-VM'; TargetOsDiskNameSuffix = '-OS'; TargetDataDiskNameSuffix = '-DATA'
                TargetNicNameSuffix = ''; TargetIpConfigurationNameSuffix = '-IP'; TargetSubnetNameSuffix = '-SUB'
                TargetLbNameSuffix = 'dr'; TargetBackendPoolNameSuffix = '-POOL'
            }
            @{
                VmGroup = 'workload-VMRG'; DiskGroup = 'workload-DISKRG'; NicGroup = 'adaptersdr'
                VnetGroup = 'networkdr'; AsgGroup = 'policies-ASGRG'; NsgGroup = 'filters'; LbGroup = 'trafficdr'
                Vm = 'vm-VM'; Os = 'os-OS'; Data = 'os-data-DATA'; Nic = 'adapter'; Subnet = 'workload-SUB'
                Nsg = 'filter-NSG'; Lb = 'lbdr'; Pool = 'web-POOL'; Ip = 'primary-IP'
            }
        }
        if ($case -eq 'SharedTlc') {
            $parameters.Remove('TargetAsgRgSuffix')
            $parameters.Remove('TargetNsgRgSuffix')
            $parameters.TargetVnetRgSuffix = '-VNETRG'
            $expected.VnetGroup = 'network-VNETRG'
            $expected.AsgGroup = 'policiesdr'
            $expected.NsgGroup = 'filtersdr'
        }
        $groups = @($expected.VmGroup, $expected.DiskGroup, $expected.NicGroup, $expected.VnetGroup,
            $expected.AsgGroup, $expected.NsgGroup, $expected.LbGroup, 'keys-KEYS')
        $targetNicId = "$dst/$($expected.NicGroup)/providers/Microsoft.Network/networkInterfaces/$($expected.Nic)"
        $targetVnetId = "$dst/$($expected.VnetGroup)/providers/Microsoft.Network/virtualNetworks/vnet-NET"
        $targetAsgId = "$dst/$($expected.AsgGroup)/providers/Microsoft.Network/applicationSecurityGroups/app-APP"
        $targetNsgId = "$dst/$($expected.NsgGroup)/providers/Microsoft.Network/networkSecurityGroups/$($expected.Nsg)"
        $targetPoolId = "$dst/$($expected.LbGroup)/providers/Microsoft.Network/loadBalancers/$($expected.Lb)/backendAddressPools/$($expected.Pool)"
        $targetDesId = "$dst/keys-KEYS/providers/Microsoft.Compute/diskEncryptionSets/des-CRYPT"
        $vmKey = "Get-AzVM/$($expected.VmGroup)/$($expected.Vm)"
        $nicKey = "Get-AzNetworkInterface/$($expected.NicGroup)/$($expected.Nic)"
        $targetReads = @{
            $vmKey = $null; $nicKey = $null
            "Get-AzDisk/$($expected.DiskGroup)/$($expected.Os)" = $null
            "Get-AzDisk/$($expected.DiskGroup)/$($expected.Data)" = $null
            "Get-AzVirtualNetwork/$($expected.VnetGroup)/vnet-NET" = [pscustomobject]@{
                Subnets = @([pscustomobject]@{ Name = $expected.Subnet; Id = "$targetVnetId/subnets/$($expected.Subnet)" })
            }
            "Get-AzApplicationSecurityGroup/$($expected.AsgGroup)/app-APP" = @{ Id = $targetAsgId }
            "Get-AzNetworkSecurityGroup/$($expected.NsgGroup)/$($expected.Nsg)" = @{ Id = $targetNsgId }
            "Get-AzLoadBalancer/$($expected.LbGroup)/$($expected.Lb)" = @{
                BackendAddressPools = @([pscustomobject]@{ Name = $expected.Pool; Id = $targetPoolId })
            }
            'Get-AzDiskEncryptionSet/keys-KEYS/des-CRYPT' = @{
                Id = $targetDesId; Location = 'italynorth'; ProvisioningState = 'Succeeded'; EncryptionType = 'EncryptionAtRestWithCustomerKey'
            }
        }
        $calls = [System.Collections.Generic.List[string]]::new()
        $writes = [System.Collections.Generic.List[string]]::new()
        $check = Invoke-VMReplication @parameters -PreflightOnly
        if ($check.Status -ne 'Succeeded' -or $writes.Count -or $check.TargetVmName -ne $expected.Vm -or
            $check.TargetVmResourceGroup -ne $expected.VmGroup -or $groups.Where({ "Get-AzResourceGroup/$_/$_" -notin $calls }).Count) {
            throw "$case preflight did not check the exact planned groups without writes: $($check.Error)"
        }
        $replica = Invoke-VMReplication @parameters
        $vm = $targetReads[$vmKey]
        $nic = $targetReads[$nicKey]
        $diskPrefix = "$dst/$($expected.DiskGroup)/providers/Microsoft.Compute/disks"
        if ($replica.Status -ne 'Succeeded' -or $writes.Count -ne 5 -or $vm.Name -ne $expected.Vm -or
            $vm.StorageProfile.OsDisk.ManagedDisk.Id -ne "$diskPrefix/$($expected.Os)" -or
            $vm.StorageProfile.DataDisks[0].ManagedDisk.Id -ne "$diskPrefix/$($expected.Data)" -or
            $vm.NetworkProfile.NetworkInterfaces[0].Id -ne $targetNicId -or $nic.NsgId -ne $targetNsgId -or
            $nic.IpConfigurations[0].Name -ne $expected.Ip -or $nic.IpConfigurations[0].Subnet.Id -ne "$targetVnetId/subnets/$($expected.Subnet)" -or
            $targetAsgId -notin $nic.IpConfigurations[0].ApplicationSecurityGroups.Id -or
            $targetPoolId -notin $nic.IpConfigurations[0].LoadBalancerBackendAddressPools.Id) {
            throw "$case did not create and attach the expected resources: $($replica.Error)"
        }
        $reuse = Invoke-VMReplication @parameters
        if ($reuse.Status -ne 'Succeeded' -or $writes.Count -ne 5) { throw "$case rewrote an existing resource or failed: $($reuse.Error)" }
        if ($case -eq 'TlcPlan') {
            $vm.StorageProfile.DataDisks[0].ManagedDisk.Id = "$diskPrefix/os-data"
            $mismatch = Invoke-VMReplication @parameters
            if ($mismatch.Error -notlike '*does not have target data disk*attached at LUN 0*' -or $writes.Count -ne 5) {
                throw 'An existing VM with the old data disk attached must not be reported as successfully reused.'
            }
            $collision = Invoke-VMReplication @parameters -PreflightOnly -TargetOsDiskNameSuffix '-data' -TargetDataDiskNameSuffix ''
            if ($collision.Error -notlike '*Multiple source disks resolve to target disk*' -or $writes.Count -ne 5) {
                throw 'A target disk name collision must stop preflight before any write.'
            }
        }
    }
}
Write-Host 'PASS: legacy paths, shared TLC with independent overrides, workload creation and reuse, and incompatible disk mappings; no Azure calls.'
