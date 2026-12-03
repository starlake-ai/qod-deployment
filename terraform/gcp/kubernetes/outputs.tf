output "cluster_name" {
  value = google_container_cluster.this.name
}

output "zone" {
  value = local.zone
}

output "kubeconfig_command" {
  description = "Writes the cluster's credentials to ./kubeconfig, not to your ~/.kube/config; then export KUBECONFIG=$PWD/kubeconfig. Needs gke-gcloud-auth-plugin, and your address in operator_cidr or api_authorized_cidrs."
  value       = "KUBECONFIG=$PWD/kubeconfig gcloud container clusters get-credentials ${google_container_cluster.this.name} --zone ${local.zone} --project ${var.project}"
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
  description = "Private IP of the Cloud SQL instance (no public endpoint exists)."
  value       = module.postgres.host
}

output "postgres_instance" {
  value = module.postgres.instance_name
}

output "psa_cidr" {
  description = "Private Service Access range (Cloud SQL private IPs are in it)."
  value       = module.network.psa_cidr
}

output "ducklake_bucket" {
  value = module.storage.bucket
}

output "data_path" {
  value = local.data_path
}

output "s3_endpoint" {
  value = local.s3.endpoint
}

output "empty_bucket_command" {
  description = "Empties the bucket, which is not force_destroy: run it before terraform destroy. It deletes every DuckLake file."
  value       = "gcloud storage rm -r 'gs://${module.storage.bucket}/**'"
}

output "anywhere_cache_zone" {
  description = "Zone of the Anywhere Cache with high_performance, null otherwise."
  value       = local.high_performance ? local.zone : null
}

output "query_pool_placement" {
  description = "Paste under a pool's cohorts[].placement in the topology manifest (qod manifest export / import) to run its query pods on the local-SSD query nodes."
  value       = yamlencode(local.query_placement)
}

output "collector_principal" {
  description = "The Workload Identity principal the collector writes to Cloud Monitoring and Cloud Logging as (google_cloud only)."
  value       = one(distinct([for m in google_project_iam_member.collector : m.member]))
}

output "logs_command" {
  description = "QoD's recent logs in Cloud Logging (google_cloud only): the collector's log qod, not GKE's own events for the namespace."
  value       = local.google_cloud ? "gcloud logging read 'logName=\"projects/${var.project}/logs/qod\" AND resource.type=\"k8s_container\" AND resource.labels.cluster_name=\"${google_container_cluster.this.name}\" AND resource.labels.namespace_name=\"${var.namespace}\"' --project ${var.project} --freshness 1h --limit 20" : null
}

output "metrics_query" {
  description = "A PromQL query of QoD's metrics in Cloud Monitoring's Metrics Explorer (google_cloud only). Managed Service for Prometheus needs an exact metric name in every selector: swap process_uptime_seconds for any other series QoD exports."
  value       = local.google_cloud ? "process_uptime_seconds{job=\"quack-on-demand\", cluster=\"${google_container_cluster.this.name}\"}" : null
}
