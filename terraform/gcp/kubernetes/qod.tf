data "google_project" "this" {
  project_id = var.project
}

locals {
  # Where the managers reach the Kubernetes API to create query pods: the
  # control plane's private endpoint, which the kubernetes endpoints hold and
  # Dataplane V2 matches after the DNAT, and the kubernetes Service's
  # ClusterIP, the first address of the Services range.
  kube_api = {
    cidrs = [
      "${google_container_cluster.this.private_cluster_config[0].private_endpoint}/32",
      "${cidrhost(var.services_cidr, 1)}/32",
    ]
    ports = [443]
  }

  collector_roles = local.google_cloud ? ["roles/monitoring.metricWriter", "roles/logging.logWriter"] : []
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
  s3_access_key         = module.storage.access_id
  s3_secret_key         = module.storage.secret
  s3_static_credentials = true # generated in this apply: unknown at plan

  flightsql_allowed_cidrs = var.flightsql_allowed_cidrs
  rest_ui_public          = var.rest_ui_public
  operator_cidr           = var.operator_cidr

  tls_mode     = var.tls_mode
  tls_cert_pem = var.tls_cert_pem
  tls_key_pem  = var.tls_key_pem

  query_default_cpu    = var.query_default_cpu
  query_default_memory = var.query_default_memory

  kube_api = local.kube_api

  telemetry_destination           = var.telemetry_destination
  telemetry_google_cloud          = local.google_cloud ? { project_id = var.project } : null
  telemetry_otlp                  = var.telemetry_otlp
  telemetry_otlp_headers          = var.telemetry_otlp_headers
  telemetry_remote_write          = var.telemetry_remote_write
  telemetry_remote_write_password = var.telemetry_remote_write_password
  telemetry_loki_password         = var.telemetry_loki_password
  storage_class                   = "standard-rwo"
  metrics_retention               = var.metrics_retention
  logs_retention                  = var.logs_retention

  # Destroy removes the release and its LoadBalancer Services (GKE's
  # forwarding rules and k8s-fw-* firewall rules go with them) while the nodes,
  # NAT and VPC still exist.
  depends_on = [google_container_node_pool.system, google_container_node_pool.query, module.network]
}

# The collector writes to Cloud Monitoring (Managed Service for Prometheus) and
# Cloud Logging as its own Kubernetes service account, through Workload
# Identity: direct principal IAM, no Google service account, no annotation.
# Nothing is ever bound to QoD's service account: the query pods share it and
# run user SQL.
resource "google_project_iam_member" "collector" {
  for_each = toset(local.collector_roles)

  project = var.project
  role    = each.value
  member  = "principal://iam.googleapis.com/projects/${data.google_project.this.number}/locations/global/workloadIdentityPools/${var.project}.svc.id.goog/subject/ns/${module.qod.collector_service_account.namespace}/sa/${module.qod.collector_service_account.name}"

  # The workload identity pool exists once a Workload Identity cluster does.
  depends_on = [google_container_cluster.this]
}
