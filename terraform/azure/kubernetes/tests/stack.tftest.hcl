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

run "cluster" {
  command = plan

  assert {
    condition = (
      azurerm_kubernetes_cluster.this.network_profile[0].network_plugin == "azure" &&
      azurerm_kubernetes_cluster.this.network_profile[0].network_plugin_mode == "overlay" &&
      azurerm_kubernetes_cluster.this.network_profile[0].network_data_plane == "cilium" &&
      azurerm_kubernetes_cluster.this.network_profile[0].network_policy == "cilium"
    )
    error_message = "Azure CNI Overlay with Cilium (the validated NetworkPolicy engine)"
  }

  assert {
    condition     = azurerm_kubernetes_cluster.this.oidc_issuer_enabled && azurerm_kubernetes_cluster.this.workload_identity_enabled
    error_message = "OIDC issuer and Workload Identity must be on"
  }

  assert {
    condition     = azurerm_kubernetes_cluster.this.identity[0].type == "UserAssigned"
    error_message = "the control plane uses a user-assigned identity, created before the cluster"
  }

  assert {
    condition     = azurerm_role_assignment.control_plane_subnet.role_definition_name == "Network Contributor"
    error_message = "the control-plane identity needs Network Contributor on the node subnet"
  }

  assert {
    condition     = azurerm_kubernetes_cluster.this.api_server_access_profile[0].authorized_ip_ranges == toset(["203.0.113.4/32"])
    error_message = "the API server accepts operator_cidr only by default"
  }

  assert {
    condition = (
      azurerm_kubernetes_cluster.this.default_node_pool[0].vm_size == "Standard_E2ds_v4" &&
      azurerm_kubernetes_cluster.this.default_node_pool[0].node_count == 2 &&
      azurerm_kubernetes_cluster.this.default_node_pool[0].upgrade_settings[0].max_surge == "1"
    )
    error_message = "system pool: 2 x Standard_E2ds_v4, one surge node"
  }

  assert {
    condition = (
      azurerm_kubernetes_cluster_node_pool.query.vm_size == "Standard_E4ds_v4" &&
      azurerm_kubernetes_cluster_node_pool.query.node_count == 1 &&
      azurerm_kubernetes_cluster_node_pool.query.os_disk_type == "Ephemeral" &&
      azurerm_kubernetes_cluster_node_pool.query.os_disk_size_gb == 100 &&
      azurerm_kubernetes_cluster_node_pool.query.kubelet_disk_type == "OS" &&
      azurerm_kubernetes_cluster_node_pool.query.upgrade_settings[0].max_unavailable == "1"
    )
    error_message = "query pool: 1 x Standard_E4ds_v4 on a 100 GiB ephemeral OS disk, no surge node"
  }

  assert {
    condition = (
      azurerm_kubernetes_cluster_node_pool.query.node_labels["qod.starlake.ai/pool"] == "query" &&
      azurerm_kubernetes_cluster_node_pool.query.node_taints == tolist(["qod.starlake.ai/query=true:NoSchedule"])
    )
    error_message = "the query pool carries the QoD label and taint"
  }

  assert {
    condition = (
      local.query_placement.nodeSelector["qod.starlake.ai/pool"] == "query" &&
      local.query_placement.tolerations[0].key == "qod.starlake.ai/query" &&
      local.query_placement.tolerations[0].value == "true" &&
      local.query_placement.tolerations[0].effect == "NoSchedule"
    )
    error_message = "the placement matches the query pool's label and taint"
  }
}

run "extra_api_server_ranges" {
  command = plan

  variables {
    api_server_extra_cidrs = ["198.51.100.7/32", "203.0.113.4/32"]
  }

  assert {
    condition     = azurerm_kubernetes_cluster.this.api_server_access_profile[0].authorized_ip_ranges == toset(["203.0.113.4/32", "198.51.100.7/32"])
    error_message = "api_server_extra_cidrs are added to operator_cidr, once each"
  }
}

run "sizes_are_variables" {
  command = plan

  variables {
    system_vm_size          = "Standard_E4ds_v6"
    system_node_count       = 3
    query_vm_size           = "Standard_L8s_v3"
    query_node_count        = 2
    query_os_disk_size_gb   = 200
    query_kubelet_disk_type = "Temporary"
  }

  assert {
    condition     = azurerm_kubernetes_cluster.this.default_node_pool[0].vm_size == "Standard_E4ds_v6" && azurerm_kubernetes_cluster.this.default_node_pool[0].node_count == 3
    error_message = "system pool size and count follow the variables"
  }

  assert {
    condition = (
      azurerm_kubernetes_cluster_node_pool.query.vm_size == "Standard_L8s_v3" &&
      azurerm_kubernetes_cluster_node_pool.query.node_count == 2 &&
      azurerm_kubernetes_cluster_node_pool.query.os_disk_size_gb == 200 &&
      azurerm_kubernetes_cluster_node_pool.query.kubelet_disk_type == "Temporary"
    )
    error_message = "query pool size, count and disks follow the variables"
  }
}

run "catalog_and_data" {
  command = plan

  assert {
    condition     = local.data_path == "az://ducklake/qod/"
    error_message = "QoD writes to az://ducklake/qod/ (Blob API, both tiers)"
  }

  assert {
    condition     = azurerm_role_assignment.qod_blob.role_definition_name == "Storage Blob Data Contributor"
    error_message = "QoD's identity holds Storage Blob Data Contributor"
  }

  # francecentral refused Burstable (SkuNotAvailable) in the live run.
  assert {
    condition     = var.db_sku == "GP_Standard_D2ds_v5"
    error_message = "the default Flexible Server SKU is GP_Standard_D2ds_v5, which francecentral accepts"
  }

  assert {
    condition     = module.postgres.port == 5432 && module.storage.container == "ducklake"
    error_message = "Flexible Server on 5432, container ducklake"
  }

  assert {
    condition     = module.storage.connection_string == null
    error_message = "the data account has shared keys off: no connection string"
  }
}

run "azure_monitor_by_default" {
  command = plan

  assert {
    condition     = length(azurerm_monitor_workspace.this) == 1 && length(azurerm_application_insights.this) == 1 && length(azurerm_log_analytics_workspace.this) == 1
    error_message = "azure_monitor (the default) creates the Azure Monitor workspace, Log Analytics and Application Insights"
  }

  assert {
    condition     = azurerm_application_insights.this[0].local_authentication_enabled == false && azurerm_application_insights.this[0].application_type == "other"
    error_message = "Application Insights accepts Entra tokens only"
  }

  assert {
    condition     = azurerm_log_analytics_workspace.this[0].retention_in_days == 30
    error_message = "logs kept 30 days by default"
  }

  assert {
    condition = (
      azurerm_role_assignment.collector_metrics[0].role_definition_name == "Monitoring Metrics Publisher" &&
      azurerm_role_assignment.collector_logs[0].role_definition_name == "Monitoring Metrics Publisher"
    )
    error_message = "the collector publishes to the data collection rule and to Application Insights"
  }

  assert {
    condition     = length(azurerm_role_assignment.monitoring_readers) == 0
    error_message = "no reader by default"
  }
}

run "monitoring_readers" {
  command = plan

  variables {
    monitoring_reader_ids = ["00000000-0000-0000-0000-000000000001"]
  }

  assert {
    condition     = azurerm_role_assignment.monitoring_readers["00000000-0000-0000-0000-000000000001"].role_definition_name == "Monitoring Data Reader"
    error_message = "monitoring_reader_ids get Monitoring Data Reader on the workspace"
  }
}

run "telemetry_none_creates_no_azure_monitor" {
  command = plan

  variables {
    telemetry_destination = "none"
    monitoring_reader_ids = ["00000000-0000-0000-0000-000000000001"]
  }

  assert {
    condition = (
      length(azurerm_monitor_workspace.this) == 0 &&
      length(azurerm_log_analytics_workspace.this) == 0 &&
      length(azurerm_application_insights.this) == 0 &&
      length(azurerm_user_assigned_identity.collector) == 0 &&
      length(azurerm_role_assignment.monitoring_readers) == 0
    )
    error_message = "without azure_monitor, no Azure Monitor resource and no collector identity"
  }
}

run "in_cluster_creates_no_azure_monitor" {
  command = plan

  variables {
    telemetry_destination = "in_cluster"
  }

  assert {
    condition     = length(azurerm_monitor_workspace.this) == 0 && length(azurerm_user_assigned_identity.collector) == 0
    error_message = "in_cluster keeps telemetry in the cluster"
  }
}

run "module_wiring" {
  command = plan

  assert {
    condition     = azurerm_federated_identity_credential.qod.subject == "system:serviceaccount:qod:qod-quack-on-demand"
    error_message = "QoD's federated credential trusts the module's service account"
  }

  assert {
    condition     = azurerm_federated_identity_credential.collector[0].subject == "system:serviceaccount:qod-telemetry:qod-otel-opentelemetry-collector"
    error_message = "the collector's federated credential trusts the module's collector service account"
  }

  assert {
    condition     = azurerm_federated_identity_credential.qod.audience == tolist(["api://AzureADTokenExchange"]) && azurerm_federated_identity_credential.collector[0].audience == tolist(["api://AzureADTokenExchange"])
    error_message = "Workload Identity audience"
  }

  assert {
    condition     = output.data_path == "az://ducklake/qod/" && output.namespace == "qod"
    error_message = "outputs: data path and namespace"
  }

  assert {
    condition = (
      yamldecode(output.query_pool_placement).nodeSelector["qod.starlake.ai/pool"] == "query" &&
      yamldecode(output.query_pool_placement).tolerations[0].key == "qod.starlake.ai/query" &&
      yamldecode(output.query_pool_placement).tolerations[0].effect == "NoSchedule"
    )
    error_message = "query_pool_placement echoes the query pool's label and taint"
  }

  assert {
    condition     = output.lb_address == null
    error_message = "nothing is exposed while flightsql_allowed_cidrs is empty"
  }
}

run "telemetry_none_has_no_collector_credential" {
  command = plan

  variables {
    telemetry_destination = "none"
  }

  assert {
    condition     = length(azurerm_federated_identity_credential.collector) == 0
    error_message = "no collector, no federated credential"
  }

  assert {
    condition     = output.prometheus_query_endpoint == null && output.log_analytics_workspace_id == null
    error_message = "no Azure Monitor outputs without azure_monitor"
  }
}

# Ids are only known after apply: a mocked apply checks the wiring between
# resources. The data collection rule and endpoint are data sources, set here.
# The three identities get distinct ids, so a swap between them fails.
run "azure_wiring" {
  command = apply

  variables {
    monitoring_reader_ids = ["00000000-0000-0000-0000-000000000001"]
  }

  override_resource {
    target = azurerm_user_assigned_identity.control_plane
    values = {
      id           = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/qodaks-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/qodaks-aks"
      principal_id = "00000000-0000-0000-0000-0000000000a1"
      client_id    = "00000000-0000-0000-0000-0000000000b1"
    }
  }

  override_resource {
    target = azurerm_user_assigned_identity.qod
    values = {
      id           = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/qodaks-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/qodaks-qod"
      principal_id = "00000000-0000-0000-0000-0000000000a2"
      client_id    = "00000000-0000-0000-0000-0000000000b2"
    }
  }

  override_resource {
    target = azurerm_user_assigned_identity.collector[0]
    values = {
      id           = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/qodaks-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/qodaks-otel"
      principal_id = "00000000-0000-0000-0000-0000000000a3"
      client_id    = "00000000-0000-0000-0000-0000000000b3"
    }
  }

  override_resource {
    target = azurerm_subnet.nodes
    values = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/qodaks-rg/providers/Microsoft.Network/virtualNetworks/qodaks-vnet/subnets/qodaks-nodes"
    }
  }

  override_data {
    target = data.azurerm_monitor_data_collection_endpoint.prometheus[0]
    values = {
      metrics_ingestion_endpoint = "https://qodaks-amw-a1b2.westeurope-1.metrics.ingest.monitor.azure.com"
    }
  }

  override_data {
    target = data.azurerm_monitor_data_collection_rule.prometheus[0]
    values = {
      immutable_id = "dcr-00000000000000000000000000000000"
    }
  }

  assert {
    condition     = local.prometheus_write_url == "https://qodaks-amw-a1b2.westeurope-1.metrics.ingest.monitor.azure.com/dataCollectionRules/dcr-00000000000000000000000000000000/streams/Microsoft-PrometheusMetrics/api/v1/write?api-version=2023-04-24"
    error_message = "remote_write URL: the DCE metrics ingestion endpoint, the DCR immutable id, the Prometheus stream"
  }

  assert {
    condition     = data.azurerm_monitor_data_collection_rule.prometheus[0].name == "qodaks-amw" && data.azurerm_monitor_data_collection_rule.prometheus[0].resource_group_name == "MA_qodaks-amw_westeurope_managed"
    error_message = "the rule's name and resource group come from the workspace's default rule id"
  }

  assert {
    condition     = azurerm_role_assignment.control_plane_subnet.scope == azurerm_subnet.nodes.id
    error_message = "Network Contributor is scoped to the node subnet"
  }

  assert {
    condition     = azurerm_kubernetes_cluster.this.default_node_pool[0].vnet_subnet_id == azurerm_subnet.nodes.id && azurerm_kubernetes_cluster_node_pool.query.vnet_subnet_id == azurerm_subnet.nodes.id
    error_message = "both pools use the node subnet"
  }

  assert {
    condition     = azurerm_role_assignment.qod_blob.scope == module.storage.container_id
    error_message = "QoD's role is scoped to the container, not the account"
  }

  assert {
    condition     = azurerm_federated_identity_credential.qod.issuer == azurerm_kubernetes_cluster.this.oidc_issuer_url && azurerm_federated_identity_credential.collector[0].issuer == azurerm_kubernetes_cluster.this.oidc_issuer_url
    error_message = "federated credentials trust the cluster's OIDC issuer"
  }

  assert {
    condition     = azurerm_federated_identity_credential.qod.user_assigned_identity_id == azurerm_user_assigned_identity.qod.id && azurerm_federated_identity_credential.collector[0].user_assigned_identity_id == azurerm_user_assigned_identity.collector[0].id
    error_message = "each federated credential belongs to its own identity"
  }

  assert {
    condition     = azurerm_role_assignment.collector_metrics[0].scope == azurerm_monitor_workspace.this[0].default_data_collection_rule_id
    error_message = "metrics publishing is scoped to the workspace's default data collection rule"
  }

  assert {
    condition     = azurerm_role_assignment.collector_logs[0].scope == azurerm_application_insights.this[0].id
    error_message = "log publishing is scoped to Application Insights"
  }

  assert {
    condition     = azurerm_application_insights.this[0].workspace_id == azurerm_log_analytics_workspace.this[0].id
    error_message = "Application Insights is workspace-based"
  }

  assert {
    condition = (
      azurerm_role_assignment.control_plane_subnet.principal_id == "00000000-0000-0000-0000-0000000000a1" &&
      azurerm_role_assignment.qod_blob.principal_id == "00000000-0000-0000-0000-0000000000a2" &&
      azurerm_role_assignment.collector_metrics[0].principal_id == "00000000-0000-0000-0000-0000000000a3" &&
      azurerm_role_assignment.collector_logs[0].principal_id == "00000000-0000-0000-0000-0000000000a3"
    )
    error_message = "each role goes to its own identity: Network Contributor to the control plane, Blob to QoD, Monitoring Metrics Publisher to the collector"
  }

  assert {
    condition = (
      azurerm_federated_identity_credential.qod.user_assigned_identity_id == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/qodaks-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/qodaks-qod" &&
      azurerm_federated_identity_credential.collector[0].user_assigned_identity_id == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/qodaks-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/qodaks-otel"
    )
    error_message = "QoD's credential belongs to QoD's identity, the collector's to the collector's"
  }

  assert {
    condition = alltrue([
      for p in concat(
        [azurerm_role_assignment.collector_metrics[0].principal_id, azurerm_role_assignment.collector_logs[0].principal_id],
        [for r in azurerm_role_assignment.monitoring_readers : r.principal_id],
      ) : p != azurerm_user_assigned_identity.qod.principal_id
    ])
    error_message = "QoD's identity holds no Monitoring role"
  }

  assert {
    condition     = output.qod_client_id == "00000000-0000-0000-0000-0000000000b2"
    error_message = "qod_client_id is QoD's identity's client id"
  }
}
