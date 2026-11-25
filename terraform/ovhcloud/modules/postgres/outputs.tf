output "host" {
  description = "Provider-issued DNS name of the cluster. Always use this, never an IP (FR-3)."
  value       = local.pg_endpoint.domain
}

output "port" {
  description = "Actual per-cluster port allocated by OVH (not 5432) unless overridden (FR-4)"
  value       = var.port_override != 0 ? var.port_override : local.pg_endpoint.port
}

output "username" {
  value = ovh_cloud_project_database_postgresql_user.admin.name
}

output "password" {
  value     = ovh_cloud_project_database_postgresql_user.admin.password
  sensitive = true
}

output "cluster_id" {
  value = ovh_cloud_project_database.pg.id
}
