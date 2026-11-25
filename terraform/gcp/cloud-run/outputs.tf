output "url" {
  description = "The service URL: REST API and admin UI (/ui/), over HTTPS with a Google-managed certificate"
  value       = google_cloud_run_v2_service.qod.uri
}

output "flightsql_uri" {
  description = "FlightSQL endpoint for ADBC, JDBC and BI tools (TLS on 443, verified certificate)"
  value       = "grpc+tls://${local.public_host}:443"
}

output "duckdb_attach" {
  description = "DuckDB Quack ATTACH string. The token is tenant=..&pool=..&user=..&password=.. (append &superuser=true for admin); personal access tokens are not accepted on this wire."
  value       = "ATTACH 'quack:${local.public_host}:443' AS qod (TYPE quack, TOKEN 'tenant=<tenant>&pool=<pool>&user=<user>&password=<password>')"
}

output "qod_cli_env" {
  description = "Environment for the qod CLI: qod login takes REST from the URL, and these point qod sql at the FlightSQL edge on 443"
  value       = "export QOD_MANAGER_URL=${local.public_url} QOD_HOST=${local.public_host} QOD_PORT=443 QOD_TLS=true"
}

output "cloud_sql_instance" {
  description = "Cloud SQL instance holding the control plane and the DuckLake catalogs"
  value       = module.postgres.instance_name
}

output "ducklake_bucket" {
  description = "GCS bucket holding the DuckLake data (empty it before terraform destroy)"
  value       = module.storage.bucket
}

output "logs_command" {
  description = "Read the manager's logs"
  value       = "gcloud logging read 'resource.type=\"cloud_run_revision\" AND resource.labels.service_name=\"${local.name}\" AND labels.container_name=\"qod\"' --project ${var.project} --limit 100 --freshness 1h"
}

# Deliberately NO secret outputs. The values live in Secret Manager
# (${local.name}-admin-password, -pg-password, -hmac-secret,
# -session-jwt-secret) and in the Terraform state: keep the state private.
