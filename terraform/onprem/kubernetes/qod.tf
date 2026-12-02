module "qod" {
  source = "../../modules/qod-kubernetes"

  namespace        = var.namespace
  qod_version      = var.qod_version
  manager_replicas = var.manager_replicas
  admin_password   = var.admin_password

  postgres          = local.postgres
  postgres_password = local.postgres_password

  data_path             = local.data_path
  s3                    = local.s3
  s3_access_key         = local.s3_access_key
  s3_secret_key         = local.s3_secret_key
  s3_static_credentials = local.bundled_s3 || var.external_s3_access_key != ""

  flightsql_allowed_cidrs = var.flightsql_allowed_cidrs
  rest_ui_public          = var.rest_ui_public
  operator_cidr           = var.operator_cidr
  lb_service_type         = local.lb_service_type
  lb_annotations          = var.lb_annotations
  lb_snat_cidrs           = var.lb_snat_cidrs
  client_extra_peers      = local.svclb_peers

  tls_mode     = var.tls_mode
  tls_cert_pem = var.tls_cert_pem
  tls_key_pem  = var.tls_key_pem

  query_default_cpu    = var.query_default_cpu
  query_default_memory = var.query_default_memory

  kube_api     = local.kube_api
  extra_egress = local.extra_egress

  telemetry_destination           = var.telemetry_destination
  telemetry_otlp                  = var.telemetry_otlp
  telemetry_otlp_headers          = var.telemetry_otlp_headers
  telemetry_remote_write          = var.telemetry_remote_write
  telemetry_remote_write_password = var.telemetry_remote_write_password
  telemetry_loki_password         = var.telemetry_loki_password
  storage_class                   = local.storage_class
  metrics_retention               = var.metrics_retention
  logs_retention                  = var.logs_retention

  depends_on = [helm_release.postgres, helm_release.seaweedfs, kubernetes_network_policy_v1.postgres]
}
