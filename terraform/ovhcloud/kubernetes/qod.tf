locals {
  lb_snat_cidrs = var.lb_snat_cidrs != null ? var.lb_snat_cidrs : [var.network_cidr]
}

module "qod" {
  source = "../../modules/qod-kubernetes"

  namespace        = var.namespace
  qod_version      = var.qod_version
  manager_replicas = var.manager_replicas
  admin_password   = var.admin_password

  postgres          = local.postgres
  postgres_password = module.postgres.password

  data_path             = local.data_path
  s3                    = local.s3
  s3_access_key         = module.s3.access_key_id
  s3_secret_key         = module.s3.secret_access_key
  s3_static_credentials = true # generated in this apply, unknown at plan

  flightsql_allowed_cidrs = var.flightsql_allowed_cidrs
  rest_ui_public          = var.rest_ui_public
  operator_cidr           = var.operator_cidr
  lb_service_type         = "LoadBalancer"
  lb_annotations          = var.lb_annotations
  lb_snat_cidrs           = local.lb_snat_cidrs

  tls_mode     = var.tls_mode
  tls_cert_pem = var.tls_cert_pem
  tls_key_pem  = var.tls_key_pem

  query_default_cpu    = var.query_default_cpu
  query_default_memory = var.query_default_memory

  kube_api = var.kube_api

  telemetry_destination           = var.telemetry_destination
  telemetry_ldp                   = var.telemetry_ldp
  telemetry_ldp_token             = var.telemetry_ldp_token
  telemetry_otlp                  = var.telemetry_otlp
  telemetry_otlp_headers          = var.telemetry_otlp_headers
  telemetry_remote_write          = var.telemetry_remote_write
  telemetry_remote_write_password = var.telemetry_remote_write_password
  telemetry_loki_password         = var.telemetry_loki_password
  storage_class                   = var.storage_class
  metrics_retention               = var.metrics_retention
  logs_retention                  = var.logs_retention

  # Created after, destroyed before, the node pools (through time_sleep), the
  # catalog and the bucket: destroy removes the Services, and with them the
  # Octavia load balancers and their floating IPs, before the network.
  depends_on = [
    terraform_data.inputs,
    time_sleep.volume_release,
    ovh_cloud_project_database_database.postgres,
    module.postgres,
    module.s3,
  ]
}
