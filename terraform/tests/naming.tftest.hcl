mock_provider "azurerm" {
  mock_data "azurerm_resource_group" {
    defaults = {
      id       = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/existing-hosting-rg"
      location = "italynorth"
    }
  }

  mock_data "azurerm_storage_account" {
    defaults = {
      id                     = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/existing-hosting-rg/providers/Microsoft.Storage/storageAccounts/existingstorageaccount"
      primary_blob_endpoint  = "https://existingstorageaccount.blob.core.windows.net/"
      primary_queue_endpoint = "https://existingstorageaccount.queue.core.windows.net/"
      primary_table_endpoint = "https://existingstorageaccount.table.core.windows.net/"
      public_network_access  = "Disabled"
    }
  }

  mock_data "azurerm_user_assigned_identity" {
    defaults = {
      id        = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/existing-hosting-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/mock-identity"
      client_id = "00000000-0000-0000-0000-000000000000"
    }
  }

  mock_resource "azurerm_virtual_network" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/existing-hosting-rg/providers/Microsoft.Network/virtualNetworks/mock-vnet"
    }
  }

  mock_resource "azurerm_subnet" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/existing-hosting-rg/providers/Microsoft.Network/virtualNetworks/mock-vnet/subnets/mock-subnet"
    }
  }

  mock_resource "azurerm_private_dns_zone" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/existing-hosting-rg/providers/Microsoft.Network/privateDnsZones/mock.example"
    }
  }

  mock_resource "azurerm_service_plan" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/existing-hosting-rg/providers/Microsoft.Web/serverfarms/mock-plan"
    }
  }

  mock_resource "azurerm_function_app_flex_consumption" {
    defaults = {
      id               = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/existing-hosting-rg/providers/Microsoft.Web/sites/mock-function"
      default_hostname = "mock-function.azurewebsites.net"
    }
  }

  mock_resource "azurerm_log_analytics_workspace" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/existing-hosting-rg/providers/Microsoft.OperationalInsights/workspaces/mock-workspace"
    }
  }
}

variables {
  hosting_subscription_id = "00000000-0000-0000-0000-000000000000"
  resource_group_name     = "existing-hosting-rg"
  storage_account_name    = "existingstorageaccount"
  source_identity_name    = "existing-source-identity"
  target_identity_name    = "existing-target-identity"
  function_app_name       = "func-naming-test"
  resource_names          = {}
  target_vnet_rg_suffix   = null
  target_tlc_rg_suffix    = null
}

run "async_storage_and_identity_are_private" {
  command = plan

  assert {
    condition = (azurerm_storage_queue.activation.name == "dr-activation" &&
      azurerm_storage_queue.poison.name == "dr-activation-poison" &&
      azurerm_storage_container.application["dr-sessions"].name == "dr-sessions" &&
      azurerm_function_app_flex_consumption.hosting.app_settings["DR_QUEUE_NAME"] == "dr-activation" &&
      azurerm_function_app_flex_consumption.hosting.app_settings["DR_QUEUE_CONNECTION__queueServiceUri"] == data.azurerm_storage_account.hosting.primary_queue_endpoint &&
      azurerm_function_app_flex_consumption.hosting.app_settings["DR_QUEUE_CONNECTION__clientId"] == data.azurerm_user_assigned_identity.source.client_id &&
      azurerm_function_app_flex_consumption.hosting.app_settings["DR_QUEUE_CONNECTION__credential"] == "managedidentity" &&
    !azurerm_function_app_flex_consumption.hosting.public_network_access_enabled)
    error_message = "The session queue must use the source identity, private endpoint and persistent session container."
  }
}

run "common_tags_reach_all_taggable_resources" {
  command = plan

  variables {
    tags = {
      acronimo = "DRCR0"
      ambiente = "test"
    }
  }

  assert {
    condition = alltrue([
      azurerm_virtual_network.hosting.tags == var.tags,
      azurerm_log_analytics_workspace.hosting.tags == var.tags,
      azurerm_application_insights.hosting.tags == var.tags,
      azurerm_service_plan.hosting.tags == var.tags,
      azurerm_function_app_flex_consumption.hosting.tags == var.tags,
      azurerm_private_dns_zone.function.tags == var.tags,
      azurerm_private_dns_zone_virtual_network_link.function.tags == var.tags,
      azurerm_private_endpoint.function.tags == var.tags,
    ])
    error_message = "All taggable Function App, networking and monitoring resources must receive the full tags map."
  }

  assert {
    condition = alltrue([
      for service in ["blob", "queue", "table"] :
      azurerm_private_dns_zone.storage[service].tags == var.tags &&
      azurerm_private_dns_zone_virtual_network_link.storage[service].tags == var.tags &&
      azurerm_private_endpoint.storage[service].tags == var.tags
    ])
    error_message = "Every Blob, Queue and Table private endpoint, zone and link must receive the full tags map."
  }
}

run "public_storage_is_rejected" {
  command = plan

  override_data {
    target = data.azurerm_storage_account.hosting
    values = { public_network_access = "Enabled" }
  }

  expect_failures = [data.azurerm_storage_account.hosting]
}

run "invalid_activation_queue_is_rejected" {
  command = plan
  variables {
    resource_names = { activation_queue = "Invalid--Queue" }
  }
  expect_failures = [var.resource_names]
}

run "default_names_preserve_compatibility" {
  command = plan

  assert {
    condition = {
      virtual_network                     = azurerm_virtual_network.hosting.name
      integration_subnet                  = azurerm_subnet.integration.name
      integration_subnet_delegation       = azurerm_subnet.integration.delegation[0].name
      private_endpoints_subnet            = azurerm_subnet.private_endpoints.name
      service_plan                        = azurerm_service_plan.hosting.name
      application_insights                = azurerm_application_insights.hosting.name
      log_analytics_workspace             = azurerm_log_analytics_workspace.hosting.name
      function_private_endpoint           = azurerm_private_endpoint.function.name
      function_private_dns_zone           = azurerm_private_dns_zone.function.name
      function_private_dns_link           = azurerm_private_dns_zone_virtual_network_link.function.name
      function_private_service_connection = azurerm_private_endpoint.function.private_service_connection[0].name
      function_private_dns_zone_group     = azurerm_private_endpoint.function.private_dns_zone_group[0].name
      function_diagnostic_setting         = azurerm_monitor_diagnostic_setting.function.name
      } == {
      virtual_network                     = "func-naming-test-vnet"
      integration_subnet                  = "function-integration"
      integration_subnet_delegation       = "flex-consumption"
      private_endpoints_subnet            = "private-endpoints"
      service_plan                        = "func-naming-test-plan"
      application_insights                = "func-naming-test-insights"
      log_analytics_workspace             = "func-naming-test-logs"
      function_private_endpoint           = "func-naming-test-endpoint"
      function_private_dns_zone           = "privatelink.azurewebsites.net"
      function_private_dns_link           = "hosting-network"
      function_private_service_connection = "function"
      function_private_dns_zone_group     = "function"
      function_diagnostic_setting         = "func-naming-test-diagnostics"
    }
    error_message = "Omitting resource_names must preserve all existing Function/network/monitoring names."
  }

  assert {
    condition = alltrue([
      for service in ["blob", "queue", "table"] :
      azurerm_private_dns_zone.storage[service].name == "privatelink.${service}.core.windows.net" &&
      azurerm_private_dns_zone_virtual_network_link.storage[service].name == "hosting-network" &&
      azurerm_private_endpoint.storage[service].name == "func-naming-test-storage-${service}" &&
      azurerm_private_endpoint.storage[service].private_service_connection[0].name == "storage-${service}" &&
      azurerm_private_endpoint.storage[service].private_dns_zone_group[0].name == "storage" &&
      azurerm_monitor_diagnostic_setting.storage_services[service].name == "func-naming-test-${service}-diagnostics"
    ])
    error_message = "Default storage resource and child-resource names must stay unchanged."
  }

  assert {
    condition = alltrue([
      for name in ["app-package", "dr-configs", "dr-logs"] : azurerm_storage_container.application[name].name == name
    ]) && azurerm_function_app_flex_consumption.hosting.app_settings["CSV_CONTAINER_NAME"] == "dr-configs" && azurerm_function_app_flex_consumption.hosting.app_settings["LOG_CONTAINER_NAME"] == "dr-logs"
    error_message = "Default container names and application settings must stay unchanged."
  }
}

run "customer_names_reach_every_resource" {
  command = plan

  variables {
    resource_names = {
      virtual_network                          = "vnet-client-host"
      integration_subnet                       = "snet-client-functions"
      integration_subnet_delegation            = "delegation-client-functions"
      private_endpoints_subnet                 = "snet-client-endpoints"
      service_plan                             = "asp-client-functions"
      application_insights                     = "appi-client-functions"
      log_analytics_workspace                  = "log-client-functions"
      deployment_container                     = "client-packages"
      csv_container                            = "client-configs"
      log_container                            = "client-logs"
      function_private_endpoint                = "pep-client-function"
      function_private_dns_zone                = "privatelink.azurewebsites.net"
      function_private_dns_link                = "link-client-function"
      function_private_service_connection      = "connection-client-function"
      function_private_dns_zone_group          = "group-client-function"
      function_diagnostic_setting              = "diagnostics-client-function"
      storage_private_endpoint_blob            = "pep-client-blob"
      storage_private_endpoint_queue           = "pep-client-queue"
      storage_private_endpoint_table           = "pep-client-table"
      storage_private_dns_zone_blob            = "privatelink.blob.core.windows.net"
      storage_private_dns_zone_queue           = "privatelink.queue.core.windows.net"
      storage_private_dns_zone_table           = "privatelink.table.core.windows.net"
      storage_private_dns_link_blob            = "link-client-blob"
      storage_private_dns_link_queue           = "link-client-queue"
      storage_private_dns_link_table           = "link-client-table"
      storage_private_service_connection_blob  = "connection-client-blob"
      storage_private_service_connection_queue = "connection-client-queue"
      storage_private_service_connection_table = "connection-client-table"
      storage_private_dns_zone_group_blob      = "group-client-blob"
      storage_private_dns_zone_group_queue     = "group-client-queue"
      storage_private_dns_zone_group_table     = "group-client-table"
      storage_diagnostic_setting_blob          = "diagnostics-client-blob"
      storage_diagnostic_setting_queue         = "diagnostics-client-queue"
      storage_diagnostic_setting_table         = "diagnostics-client-table"
    }
  }

  assert {
    condition = alltrue([
      azurerm_virtual_network.hosting.name == var.resource_names["virtual_network"],
      azurerm_subnet.integration.name == var.resource_names["integration_subnet"],
      azurerm_subnet.integration.delegation[0].name == var.resource_names["integration_subnet_delegation"],
      azurerm_subnet.private_endpoints.name == var.resource_names["private_endpoints_subnet"],
      azurerm_service_plan.hosting.name == var.resource_names["service_plan"],
      azurerm_application_insights.hosting.name == var.resource_names["application_insights"],
      azurerm_log_analytics_workspace.hosting.name == var.resource_names["log_analytics_workspace"],
      azurerm_private_endpoint.function.name == var.resource_names["function_private_endpoint"],
      azurerm_private_dns_zone.function.name == var.resource_names["function_private_dns_zone"],
      azurerm_private_dns_zone_virtual_network_link.function.name == var.resource_names["function_private_dns_link"],
      azurerm_private_endpoint.function.private_service_connection[0].name == var.resource_names["function_private_service_connection"],
      azurerm_private_endpoint.function.private_dns_zone_group[0].name == var.resource_names["function_private_dns_zone_group"],
      azurerm_monitor_diagnostic_setting.function.name == var.resource_names["function_diagnostic_setting"]
    ])
    error_message = "Customer overrides must reach every Function/network/monitoring resource name."
  }

  assert {
    condition = alltrue([
      for service in ["blob", "queue", "table"] :
      azurerm_private_dns_zone.storage[service].name == var.resource_names["storage_private_dns_zone_${service}"] &&
      azurerm_private_dns_zone_virtual_network_link.storage[service].name == var.resource_names["storage_private_dns_link_${service}"] &&
      azurerm_private_endpoint.storage[service].name == var.resource_names["storage_private_endpoint_${service}"] &&
      azurerm_private_endpoint.storage[service].private_service_connection[0].name == var.resource_names["storage_private_service_connection_${service}"] &&
      azurerm_private_endpoint.storage[service].private_dns_zone_group[0].name == var.resource_names["storage_private_dns_zone_group_${service}"] &&
      azurerm_monitor_diagnostic_setting.storage_services[service].name == var.resource_names["storage_diagnostic_setting_${service}"]
    ])
    error_message = "Customer overrides must reach all storage resource and child-resource names."
  }

  assert {
    condition = (azurerm_storage_container.application["app-package"].name == "client-packages" &&
      azurerm_storage_container.application["dr-configs"].name == "client-configs" &&
      azurerm_storage_container.application["dr-logs"].name == "client-logs" &&
      azurerm_function_app_flex_consumption.hosting.storage_container_endpoint == "https://existingstorageaccount.blob.core.windows.net/client-packages" &&
      azurerm_function_app_flex_consumption.hosting.app_settings["CSV_CONTAINER_NAME"] == "client-configs" &&
      azurerm_function_app_flex_consumption.hosting.app_settings["LOG_CONTAINER_NAME"] == "client-logs" &&
    output.deployment_container_name == "client-packages" && output.csv_container_name == "client-configs" && output.log_container_name == "client-logs")
    error_message = "Renamed containers must propagate to deployment, runtime settings and operator outputs."
  }
}

run "partial_override_preserves_other_defaults" {
  command = plan

  variables {
    resource_names = { csv_container = "client-configs" }
  }

  assert {
    condition = (azurerm_virtual_network.hosting.name == "func-naming-test-vnet" &&
      azurerm_service_plan.hosting.name == "func-naming-test-plan" &&
      azurerm_storage_container.application["app-package"].name == "app-package" &&
      azurerm_storage_container.application["dr-logs"].name == "dr-logs" &&
      azurerm_function_app_flex_consumption.hosting.app_settings["CSV_CONTAINER_NAME"] == "client-configs" &&
    azurerm_function_app_flex_consumption.hosting.app_settings["LOG_CONTAINER_NAME"] == "dr-logs")
    error_message = "A partial naming override must leave unrelated defaults unchanged."
  }
}

run "subscription_and_resource_suffixes_are_independent" {
  command = plan
  variables {
    target_name_suffix         = "-MS-DR"
    target_subscription_suffix = "-DR"
  }
  assert {
    condition = (azurerm_function_app_flex_consumption.hosting.app_settings["TARGET_SUBSCRIPTION_SUFFIX"] == "-DR" &&
      azurerm_function_app_flex_consumption.hosting.app_settings["TARGET_RESOURCE_GROUP_SUFFIX"] == "-MS-DR" &&
      azurerm_function_app_flex_consumption.hosting.app_settings["TARGET_VNET_NAME_SUFFIX"] == "-MS-DR" &&
      azurerm_function_app_flex_consumption.hosting.app_settings["TARGET_VNET_RG_SUFFIX"] == "-MS-DR" &&
    azurerm_function_app_flex_consumption.hosting.app_settings["TARGET_DES_NAME_SUFFIX"] == "-MS-DR")
    error_message = "Without overrides, workload and network Resource Groups must inherit the resource suffix without changing the subscription mapping."
  }
}

run "workload_group_suffix_does_not_change_other_suffixes" {
  command = plan

  variables {
    target_resource_group_suffix = "-RECOVERY"
    target_name_suffix           = "-MS-DR"
    target_subscription_suffix   = "-DR"
  }

  assert {
    condition     = azurerm_function_app_flex_consumption.hosting.app_settings["TARGET_RESOURCE_GROUP_SUFFIX"] == "-RECOVERY"
    error_message = "The workload and NIC Resource Groups must use the explicit Resource Group suffix."
  }

  assert {
    condition = alltrue([
      for setting, suffix in {
        TARGET_SUBSCRIPTION_SUFFIX = "-DR"
        TARGET_VNET_NAME_SUFFIX    = "-MS-DR"
        TARGET_VNET_RG_SUFFIX      = "-MS-DR"
        TARGET_LB_NAME_SUFFIX      = "-MS-DR"
        TARGET_LB_RG_SUFFIX        = "-MS-DR"
        TARGET_DES_NAME_SUFFIX     = "-MS-DR"
        TARGET_DES_RG_SUFFIX       = "-MS-DR"
        TARGET_ASG_NAME_SUFFIX     = "-MS-DR"
      } : azurerm_function_app_flex_consumption.hosting.app_settings[setting] == suffix
    ])
    error_message = "Changing the workload Resource Group suffix must not affect subscription, networking or encryption suffixes."
  }
}

run "empty_workload_group_suffix_is_rejected" {
  command = plan
  variables {
    target_resource_group_suffix = ""
  }
  expect_failures = [var.target_resource_group_suffix]
}

run "padded_workload_group_suffix_is_rejected" {
  command = plan
  variables {
    target_resource_group_suffix = " -RECOVERY "
  }
  expect_failures = [var.target_resource_group_suffix]
}

run "vnet_group_suffix_does_not_change_other_suffixes" {
  command = plan

  variables {
    target_vnet_rg_suffix        = "dr"
    target_resource_group_suffix = "-RECOVERY"
    target_des_rg_suffix         = "-KEYS"
    target_name_suffix           = "-DR"
    target_subscription_suffix   = "-SUB-DR"
  }

  assert {
    condition = alltrue([
      for setting, suffix in {
        TARGET_VNET_RG_SUFFIX        = "dr"
        TARGET_VNET_NAME_SUFFIX      = "-DR"
        TARGET_ASG_NAME_SUFFIX       = "-DR"
        TARGET_RESOURCE_GROUP_SUFFIX = "-RECOVERY"
        TARGET_SUBSCRIPTION_SUFFIX   = "-SUB-DR"
        TARGET_LB_NAME_SUFFIX        = "-DR"
        TARGET_LB_RG_SUFFIX          = "-DR"
        TARGET_DES_NAME_SUFFIX       = "-DR"
        TARGET_DES_RG_SUFFIX         = "-KEYS"
      } : azurerm_function_app_flex_consumption.hosting.app_settings[setting] == suffix
    ])
    error_message = "The exact network Resource Group suffix must reach TARGET_VNET_RG_SUFFIX without changing any other target suffix."
  }

  assert {
    condition     = !contains(keys(azurerm_function_app_flex_consumption.hosting.app_settings), "TARGET_TLC_RG_SUFFIX")
    error_message = "Unless TLC is explicitly configured, preserve the routing of existing environments."
  }
}

run "common_tlc_suffix_reaches_network_groups_without_changing_infrastructure" {
  command = plan

  variables {
    target_tlc_rg_suffix         = "dr"
    target_resource_group_suffix = "-INFRA"
    target_name_suffix           = "-NAMES"
  }

  assert {
    condition = alltrue([
      for setting, suffix in {
        TARGET_TLC_RG_SUFFIX         = "dr"
        TARGET_VNET_RG_SUFFIX        = "dr"
        TARGET_LB_RG_SUFFIX          = "dr"
        TARGET_RESOURCE_GROUP_SUFFIX = "-INFRA"
        TARGET_DES_RG_SUFFIX         = "-NAMES"
        TARGET_VNET_NAME_SUFFIX      = "-NAMES"
        TARGET_LB_NAME_SUFFIX        = "-NAMES"
      } : azurerm_function_app_flex_consumption.hosting.app_settings[setting] == suffix
    ])
    error_message = "The TLC group suffix must reach VNet and Load Balancer independently of workload groups and network names."
  }

  assert {
    condition = alltrue([
      for setting in ["TARGET_ASG_RG_SUFFIX", "TARGET_NSG_RG_SUFFIX", "TARGET_NIC_RG_SUFFIX", "TARGET_NIC_NAME_SUFFIX"] :
      !contains(keys(azurerm_function_app_flex_consumption.hosting.app_settings), setting)
    ])
    error_message = "Omitted per-resource overrides must not suppress the common TLC suffix or legacy NIC name."
  }
}

run "target_name_overrides_are_independent" {
  command = plan

  variables {
    target_tlc_rg_suffix                = "dr"
    target_vm_name_suffix               = "-VM"
    target_vm_rg_suffix                 = "-VMRG"
    target_os_disk_name_suffix          = "-OS"
    target_data_disk_name_suffix        = "-DATA"
    target_disk_rg_suffix               = "-DISKRG"
    target_nic_name_suffix              = ""
    target_nic_rg_suffix                = "-NICRG"
    target_ip_configuration_name_suffix = "-IP"
    target_vnet_name_suffix             = "dr"
    target_vnet_rg_suffix               = "-VNETRG"
    target_subnet_name_suffix           = "-SUB"
    target_asg_name_suffix              = "-ASG"
    target_asg_rg_suffix                = "-ASGRG"
    target_nsg_name_suffix              = "-NSG"
    target_nsg_rg_suffix                = ""
    target_lb_name_suffix               = "-LB"
    target_lb_rg_suffix                 = "-LBRG"
    target_backend_pool_name_suffix     = "-POOL"
    target_des_name_suffix              = "-CRYPT"
    target_des_rg_suffix                = "-KEYSRG"
  }

  assert {
    condition = alltrue([
      for setting, suffix in {
        TARGET_TLC_RG_SUFFIX                = "dr"
        TARGET_VM_NAME_SUFFIX               = "-VM"
        TARGET_VM_RG_SUFFIX                 = "-VMRG"
        TARGET_OS_DISK_NAME_SUFFIX          = "-OS"
        TARGET_DATA_DISK_NAME_SUFFIX        = "-DATA"
        TARGET_DISK_RG_SUFFIX               = "-DISKRG"
        TARGET_NIC_NAME_SUFFIX              = ""
        TARGET_NIC_RG_SUFFIX                = "-NICRG"
        TARGET_IP_CONFIGURATION_NAME_SUFFIX = "-IP"
        TARGET_VNET_NAME_SUFFIX             = "dr"
        TARGET_VNET_RG_SUFFIX               = "-VNETRG"
        TARGET_SUBNET_NAME_SUFFIX           = "-SUB"
        TARGET_ASG_NAME_SUFFIX              = "-ASG"
        TARGET_ASG_RG_SUFFIX                = "-ASGRG"
        TARGET_NSG_NAME_SUFFIX              = "-NSG"
        TARGET_NSG_RG_SUFFIX                = ""
        TARGET_LB_NAME_SUFFIX               = "-LB"
        TARGET_LB_RG_SUFFIX                 = "-LBRG"
        TARGET_BACKEND_POOL_NAME_SUFFIX     = "-POOL"
        TARGET_DES_NAME_SUFFIX              = "-CRYPT"
        TARGET_DES_RG_SUFFIX                = "-KEYSRG"
      } : azurerm_function_app_flex_consumption.hosting.app_settings[setting] == suffix
    ])
    error_message = "Every resource name and group must receive its own literal suffix, including an explicit empty string."
  }
}

run "empty_network_group_suffix_preserves_the_source_group_names" {
  command = plan

  variables {
    target_vnet_rg_suffix = ""
    target_name_suffix    = "-DR"
  }

  assert {
    condition = (
      azurerm_function_app_flex_consumption.hosting.app_settings["TARGET_VNET_RG_SUFFIX"] == "" &&
      azurerm_function_app_flex_consumption.hosting.app_settings["TARGET_VNET_NAME_SUFFIX"] == "-DR"
    )
    error_message = "An explicit empty network Resource Group suffix must be preserved without clearing the network resource name suffix."
  }
}

run "padded_network_group_suffix_is_rejected" {
  command = plan
  variables {
    target_vnet_rg_suffix = " dr "
  }
  expect_failures = [var.target_vnet_rg_suffix]
}

run "des_name_suffix_does_not_change_other_suffixes" {
  command = plan

  variables {
    target_des_name_suffix       = "-BOLLA"
    target_resource_group_suffix = "-RECOVERY"
    target_name_suffix           = "-MS-DR"
    target_subscription_suffix   = "-DR"
  }

  assert {
    condition = alltrue([
      for setting, suffix in {
        TARGET_DES_NAME_SUFFIX       = var.target_des_name_suffix
        TARGET_DES_RG_SUFFIX         = var.target_name_suffix
        TARGET_RESOURCE_GROUP_SUFFIX = var.target_resource_group_suffix
        TARGET_SUBSCRIPTION_SUFFIX   = var.target_subscription_suffix
        TARGET_VNET_NAME_SUFFIX      = var.target_name_suffix
        TARGET_VNET_RG_SUFFIX        = var.target_name_suffix
        TARGET_LB_NAME_SUFFIX        = var.target_name_suffix
        TARGET_LB_RG_SUFFIX          = var.target_name_suffix
        TARGET_ASG_NAME_SUFFIX       = var.target_name_suffix
      } : azurerm_function_app_flex_consumption.hosting.app_settings[setting] == suffix
    ])
    error_message = "Overriding the Disk Encryption Set name must not affect its Resource Group or any other target suffix."
  }
}

run "empty_des_name_suffix_preserves_the_source_name" {
  command = plan

  variables {
    target_des_name_suffix = ""
    target_name_suffix     = "-MS-DR"
  }

  assert {
    condition = (
      azurerm_function_app_flex_consumption.hosting.app_settings["TARGET_DES_NAME_SUFFIX"] == "" &&
      azurerm_function_app_flex_consumption.hosting.app_settings["TARGET_DES_RG_SUFFIX"] == var.target_name_suffix
    )
    error_message = "An explicit empty Disk Encryption Set name suffix must not inherit the general suffix or clear the Resource Group suffix."
  }
}

run "invalid_des_name_suffix_is_rejected" {
  command = plan
  variables {
    target_des_name_suffix = "-INVALID/SUFFIX"
  }
  expect_failures = [var.target_des_name_suffix]
}

run "des_group_suffix_does_not_change_other_suffixes" {
  command = plan

  variables {
    target_des_rg_suffix         = "-KEYS"
    target_des_name_suffix       = "-BOLLA"
    target_resource_group_suffix = "-RECOVERY"
    target_name_suffix           = "-MS-DR"
    target_subscription_suffix   = "-DR"
  }

  assert {
    condition = alltrue([
      for setting, suffix in {
        TARGET_DES_RG_SUFFIX         = "-KEYS"
        TARGET_DES_NAME_SUFFIX       = "-BOLLA"
        TARGET_RESOURCE_GROUP_SUFFIX = "-RECOVERY"
        TARGET_SUBSCRIPTION_SUFFIX   = "-DR"
        TARGET_VNET_NAME_SUFFIX      = "-MS-DR"
        TARGET_VNET_RG_SUFFIX        = "-MS-DR"
        TARGET_LB_NAME_SUFFIX        = "-MS-DR"
        TARGET_LB_RG_SUFFIX          = "-MS-DR"
        TARGET_ASG_NAME_SUFFIX       = "-MS-DR"
      } : azurerm_function_app_flex_consumption.hosting.app_settings[setting] == suffix
    ])
    error_message = "Overriding the Disk Encryption Set Resource Group must not affect its name or any other target suffix."
  }
}

run "empty_des_group_suffix_preserves_the_source_group_name" {
  command = plan

  variables {
    target_des_rg_suffix = ""
    target_name_suffix   = "-MS-DR"
  }

  assert {
    condition = (
      azurerm_function_app_flex_consumption.hosting.app_settings["TARGET_DES_RG_SUFFIX"] == "" &&
      azurerm_function_app_flex_consumption.hosting.app_settings["TARGET_DES_NAME_SUFFIX"] == "-MS-DR"
    )
    error_message = "An explicit empty Disk Encryption Set Resource Group suffix must not inherit the general suffix or clear the name suffix."
  }
}

run "padded_des_group_suffix_is_rejected" {
  command = plan
  variables {
    target_des_rg_suffix = " -KEYS "
  }
  expect_failures = [var.target_des_rg_suffix]
}

run "unknown_naming_key_is_rejected" {
  command = plan
  variables {
    resource_names = { virtual_netwrok = "misspelled-key" }
  }
  expect_failures = [var.resource_names]
}

run "empty_name_is_rejected" {
  command = plan
  variables {
    resource_names = { service_plan = "" }
  }
  expect_failures = [var.resource_names]
}

run "null_name_is_rejected" {
  command = plan
  variables {
    resource_names = { service_plan = null }
  }
  expect_failures = [var.resource_names]
}

run "whitespace_name_is_rejected" {
  command = plan
  variables {
    resource_names = { service_plan = " client-plan " }
  }
  expect_failures = [var.resource_names]
}

run "invalid_container_name_is_rejected" {
  command = plan
  variables {
    resource_names = { csv_container = "Invalid_Container" }
  }
  expect_failures = [var.resource_names]
}

run "duplicate_container_names_are_rejected" {
  command = plan
  variables {
    resource_names = { csv_container = "app-package" }
  }
  expect_failures = [var.resource_names]
}

run "incompatible_private_dns_zone_is_rejected" {
  command = plan
  variables {
    resource_names = { function_private_dns_zone = "client.example" }
  }
  expect_failures = [var.resource_names]
}