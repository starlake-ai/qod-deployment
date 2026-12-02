# telemetry_destination = "azure_monitor": metrics to an Azure Monitor
# workspace (managed Prometheus, so QoD's PromQL dashboard keeps working),
# logs to a workspace-based Application Insights. The collector signs both
# with its own identity through Workload Identity; no key or token exists.

resource "azurerm_monitor_workspace" "this" {
  count               = local.azure_monitor ? 1 : 0
  name                = "${local.name}-amw"
  location            = var.location
  resource_group_name = azurerm_resource_group.this.name
}

# The workspace's default data collection rule and endpoint (in its managed
# resource group) give the remote_write URL. Ids have the form
# /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Insights/<type>/<name>.
locals {
  dcr_id_parts = local.azure_monitor ? split("/", azurerm_monitor_workspace.this[0].default_data_collection_rule_id) : []
  dce_id_parts = local.azure_monitor ? split("/", azurerm_monitor_workspace.this[0].default_data_collection_endpoint_id) : []
}

data "azurerm_monitor_data_collection_rule" "prometheus" {
  count               = local.azure_monitor ? 1 : 0
  name                = local.dcr_id_parts[8]
  resource_group_name = local.dcr_id_parts[4]
}

data "azurerm_monitor_data_collection_endpoint" "prometheus" {
  count               = local.azure_monitor ? 1 : 0
  name                = local.dce_id_parts[8]
  resource_group_name = local.dce_id_parts[4]
}

locals {
  prometheus_write_url = local.azure_monitor ? join("", [
    data.azurerm_monitor_data_collection_endpoint.prometheus[0].metrics_ingestion_endpoint,
    "/dataCollectionRules/",
    data.azurerm_monitor_data_collection_rule.prometheus[0].immutable_id,
    "/streams/Microsoft-PrometheusMetrics/api/v1/write?api-version=2023-04-24",
  ]) : ""
}

resource "azurerm_log_analytics_workspace" "this" {
  count               = local.azure_monitor ? 1 : 0
  name                = "${local.name}-logs"
  location            = var.location
  resource_group_name = azurerm_resource_group.this.name
  sku                 = "PerGB2018"
  retention_in_days   = var.log_retention_days
}

# Local auth off: the instrumentation key in the connection string no longer
# admits anything, only Entra tokens do.
resource "azurerm_application_insights" "this" {
  count                        = local.azure_monitor ? 1 : 0
  name                         = "${local.name}-appi"
  location                     = var.location
  resource_group_name          = azurerm_resource_group.this.name
  workspace_id                 = azurerm_log_analytics_workspace.this[0].id
  application_type             = "other"
  local_authentication_enabled = false
}

# The collector's identity, separate from QoD's data identity.
resource "azurerm_user_assigned_identity" "collector" {
  count               = local.azure_monitor ? 1 : 0
  name                = "${local.name}-otel"
  location            = var.location
  resource_group_name = azurerm_resource_group.this.name
}

resource "azurerm_role_assignment" "collector_metrics" {
  count                = local.azure_monitor ? 1 : 0
  scope                = azurerm_monitor_workspace.this[0].default_data_collection_rule_id
  role_definition_name = "Monitoring Metrics Publisher"
  principal_id         = azurerm_user_assigned_identity.collector[0].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "collector_logs" {
  count                = local.azure_monitor ? 1 : 0
  scope                = azurerm_application_insights.this[0].id
  role_definition_name = "Monitoring Metrics Publisher"
  principal_id         = azurerm_user_assigned_identity.collector[0].principal_id
  principal_type       = "ServicePrincipal"
}

# Readers of the workspace's Prometheus query endpoint (the smoke test, a
# Grafana instance's identity).
resource "azurerm_role_assignment" "monitoring_readers" {
  for_each             = local.azure_monitor ? toset(var.monitoring_reader_ids) : toset([])
  scope                = azurerm_monitor_workspace.this[0].id
  role_definition_name = "Monitoring Data Reader"
  principal_id         = each.value
}
