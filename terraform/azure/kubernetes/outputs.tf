output "resource_group" {
  value = azurerm_resource_group.this.name
}

output "cluster_name" {
  value = azurerm_kubernetes_cluster.this.name
}

output "kubeconfig_command" {
  description = "Writes the cluster's kubeconfig to a file of its own (never ~/.kube/config); then export KUBECONFIG=$PWD/kubeconfig."
  value       = "az aks get-credentials --resource-group ${azurerm_resource_group.this.name} --name ${azurerm_kubernetes_cluster.this.name} --file kubeconfig"
}

output "namespace" {
  value = module.qod.namespace
}

output "lb_address" {
  description = "Flight SQL (31338) and Quack (9494) address. Null until flightsql_allowed_cidrs is set."
  value       = module.qod.lb_address
}

output "admin_ui_command" {
  value = module.qod.admin_ui_command
}

output "admin_password_command" {
  value = module.qod.admin_password_command
}

output "tls_cert_pem" {
  value = module.qod.tls_cert_pem
}

output "grafana_command" {
  value = module.qod.grafana_command
}

output "grafana_password_command" {
  value = module.qod.grafana_password_command
}

output "postgres_host" {
  value = module.postgres.host
}

output "storage_account" {
  value = module.storage.account_name
}

output "data_path" {
  value = local.data_path
}

output "qod_client_id" {
  description = "Client id of QoD's identity (Storage Blob Data Contributor on the container)."
  value       = azurerm_user_assigned_identity.qod.client_id
}

output "prometheus_query_endpoint" {
  description = "PromQL endpoint of the Azure Monitor workspace (azure_monitor). Callers need Monitoring Data Reader (monitoring_reader_ids)."
  value       = local.azure_monitor ? azurerm_monitor_workspace.this[0].query_endpoint : null
}

output "log_analytics_workspace_id" {
  description = "Workspace (customer) id for az monitor log-analytics query; QoD's logs are in the AppTraces table (azure_monitor)."
  value       = local.azure_monitor ? azurerm_log_analytics_workspace.this[0].workspace_id : null
}

output "query_pool_placement" {
  description = "Paste under a pool's cohorts[].placement in the topology manifest (qod manifest export / import) to run its query pods on the query node pool."
  value       = yamlencode(local.query_placement)
}
