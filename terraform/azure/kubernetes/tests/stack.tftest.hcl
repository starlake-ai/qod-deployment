# azurerm checks the shape of every resource id it is given, even under a
# mock, so the mocks return real-format ids (the subscription is all zeros).
mock_provider "azurerm" {
  mock_resource "azurerm_resource_group" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/qodaks-rg"
    }
  }
  mock_resource "azurerm_virtual_network" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/qodaks-rg/providers/Microsoft.Network/virtualNetworks/qodaks-vnet"
    }
  }
  mock_resource "azurerm_subnet" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/qodaks-rg/providers/Microsoft.Network/virtualNetworks/qodaks-vnet/subnets/qodaks-subnet"
    }
  }
  mock_resource "azurerm_user_assigned_identity" {
    defaults = {
      id           = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/qodaks-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/qodaks-identity"
      principal_id = "00000000-0000-0000-0000-0000000000a1"
      client_id    = "00000000-0000-0000-0000-0000000000b1"
    }
  }
  mock_resource "azurerm_kubernetes_cluster" {
    defaults = {
      id              = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/qodaks-rg/providers/Microsoft.ContainerService/managedClusters/qodaks-aks"
      oidc_issuer_url = "https://westeurope.oic.prod-aks.azure.com/00000000-0000-0000-0000-000000000000/00000000-0000-0000-0000-0000000000c1/"
      # The kubernetes and helm providers base64-decode these.
      kube_config = [{
        host                   = "https://qodaks-00000000.hcp.westeurope.azmk8s.io:443"
        client_certificate     = "Y2VydA=="
        client_key             = "a2V5"
        cluster_ca_certificate = "Y2E="
        username               = "clusterUser_qodaks-rg_qodaks-aks"
        password               = ""
      }]
    }
  }
  mock_resource "azurerm_storage_account" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/qodaks-rg/providers/Microsoft.Storage/storageAccounts/qodaks000000000000"
    }
  }
  mock_resource "azurerm_storage_container" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/qodaks-rg/providers/Microsoft.Storage/storageAccounts/qodaks000000000000/blobServices/default/containers/ducklake"
    }
  }
  mock_resource "azurerm_private_dns_zone" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/qodaks-rg/providers/Microsoft.Network/privateDnsZones/qodaks.private.postgres.database.azure.com"
    }
  }
  mock_resource "azurerm_postgresql_flexible_server" {
    defaults = {
      id   = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/qodaks-rg/providers/Microsoft.DBforPostgreSQL/flexibleServers/qodaks-pg-000000"
      fqdn = "qodaks-pg-000000.private.postgres.database.azure.com"
    }
  }
  mock_resource "azurerm_monitor_workspace" {
    defaults = {
      id                                  = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/qodaks-rg/providers/Microsoft.Monitor/accounts/qodaks-amw"
      default_data_collection_rule_id     = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/MA_qodaks-amw_westeurope_managed/providers/Microsoft.Insights/dataCollectionRules/qodaks-amw"
      default_data_collection_endpoint_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/MA_qodaks-amw_westeurope_managed/providers/Microsoft.Insights/dataCollectionEndpoints/qodaks-amw"
    }
  }
  mock_resource "azurerm_log_analytics_workspace" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/qodaks-rg/providers/Microsoft.OperationalInsights/workspaces/qodaks-logs"
    }
  }
  mock_resource "azurerm_application_insights" {
    defaults = {
      id                = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/qodaks-rg/providers/Microsoft.Insights/components/qodaks-appi"
      connection_string = "InstrumentationKey=00000000-0000-0000-0000-000000000000;IngestionEndpoint=https://westeurope-5.in.applicationinsights.azure.com/"
    }
  }
}
mock_provider "kubernetes" {}
mock_provider "helm" {}
# Storage account and server names must be lowercase letters and digits.
mock_provider "random" {
  mock_resource "random_string" {
    defaults = {
      result = "a1b2c3d4e5f6"
    }
  }
}
mock_provider "tls" {}

variables {
  operator_cidr = "203.0.113.4/32"
}

run "network" {
  command = plan

  assert {
    condition     = azurerm_resource_group.this.name == "qodaks-rg"
    error_message = "one resource group, <prefix>-rg"
  }

  assert {
    condition     = azurerm_virtual_network.this.address_space == toset(["10.42.0.0/16"])
    error_message = "the VNet defaults to 10.42.0.0/16, clear of the pod and service ranges"
  }

  assert {
    condition     = azurerm_subnet.nodes.address_prefixes == tolist(["10.42.1.0/24"]) && azurerm_subnet.postgres.address_prefixes == tolist(["10.42.2.0/24"])
    error_message = "node subnet /24 number 1, PostgreSQL subnet /24 number 2"
  }

  assert {
    condition     = azurerm_subnet.postgres.delegation[0].service_delegation[0].name == "Microsoft.DBforPostgreSQL/flexibleServers"
    error_message = "the PostgreSQL subnet is delegated to Flexible Server"
  }

  assert {
    condition     = azurerm_subnet.nodes.default_outbound_access_enabled == false && azurerm_subnet.postgres.default_outbound_access_enabled == false
    error_message = "no implicit default outbound access: nodes leave through the cluster's load balancer"
  }
}

run "rejects_a_bad_operator_cidr" {
  command = plan

  variables {
    operator_cidr = "203.0.113.4"
  }

  expect_failures = [var.operator_cidr]
}

run "rejects_one_system_node" {
  command = plan

  variables {
    system_node_count = 1
  }

  expect_failures = [var.system_node_count]
}

run "rejects_other_clouds_destinations" {
  command = plan

  variables {
    telemetry_destination = "cloudwatch"
  }

  expect_failures = [var.telemetry_destination]
}

run "rejects_bad_choices" {
  command = plan

  variables {
    object_storage_tier      = "premium"
    storage_replication_type = "GRS"
    query_kubelet_disk_type  = "NVMe"
    name_prefix              = "QoD-AKS"
    api_server_extra_cidrs   = ["198.51.100.7"]
  }

  expect_failures = [
    var.object_storage_tier,
    var.storage_replication_type,
    var.query_kubelet_disk_type,
    var.name_prefix,
    var.api_server_extra_cidrs,
  ]
}
