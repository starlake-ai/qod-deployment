module "qod" {
  source = "../../modules/qod-kubernetes"

  namespace        = var.namespace
  qod_version      = var.qod_version
  manager_replicas = var.manager_replicas
  admin_password   = var.admin_password

  postgres = {
    host     = module.postgres.host
    port     = module.postgres.port
    user     = module.postgres.username
    database = "qod"
    cidr     = local.pg_subnet_cidr
  }
  postgres_password = module.postgres.password

  data_path = local.data_path
  azure = {
    account_name = module.storage.account_name
    client_id    = azurerm_user_assigned_identity.qod.client_id
  }

  flightsql_allowed_cidrs = var.flightsql_allowed_cidrs
  rest_ui_public          = var.rest_ui_public
  operator_cidr           = var.operator_cidr

  tls_mode     = var.tls_mode
  tls_cert_pem = var.tls_cert_pem
  tls_key_pem  = var.tls_key_pem

  query_default_cpu    = var.query_default_cpu
  query_default_memory = var.query_default_memory

  telemetry_destination = var.telemetry_destination
  telemetry_azure_monitor = local.azure_monitor ? {
    metrics_ingestion_url = local.prometheus_write_url
    client_id             = azurerm_user_assigned_identity.collector[0].client_id
  } : null
  telemetry_app_insights_connection_string = local.azure_monitor ? azurerm_application_insights.this[0].connection_string : ""
  telemetry_otlp                           = var.telemetry_otlp
  telemetry_otlp_headers                   = var.telemetry_otlp_headers
  telemetry_remote_write                   = var.telemetry_remote_write
  telemetry_remote_write_password          = var.telemetry_remote_write_password
  telemetry_loki_password                  = var.telemetry_loki_password
  storage_class                            = "managed-csi"
  metrics_retention                        = var.metrics_retention
  logs_retention                           = var.logs_retention

  # Destroy removes the module's LoadBalancer Services (and with them the
  # Azure load balancer rules and public IPs) while the nodes still run.
  depends_on = [azurerm_kubernetes_cluster_node_pool.query]
}
