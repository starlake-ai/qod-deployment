output "manager_public_ip" {
  description = "Elastic IP of the manager VM"
  value       = module.instance.public_ip
}

output "rest_ui_url" {
  description = "REST + UI endpoint (plain HTTP; only the FlightSQL edge is TLS)"
  value       = "http://${module.instance.public_ip}:20900"
}

output "flightsql_endpoint" {
  description = "Arrow FlightSQL edge (TLS)"
  value       = "${module.instance.public_ip}:31338"
}

output "rds_host" {
  value = module.rds.host
}

output "ducklake_storage" {
  description = "Where DuckLake parquet data lives (nvme = local/ephemeral, s3 = durable)"
  value       = var.ducklake_storage
}

output "ducklake_bucket" {
  description = "S3 bucket for DuckLake data (null when ducklake_storage = nvme)"
  value       = var.ducklake_storage == "s3" ? module.s3[0].bucket : null
}

output "admin_password" {
  description = "Admin password (custom if set, else generated)"
  value       = local.admin_password
  sensitive   = true
}

output "api_key" {
  description = "Generated QOD_API_KEY"
  value       = random_password.api_key.result
  sensitive   = true
}

output "s3_logs_bucket" {
  value = var.ducklake_storage == "s3" ? module.s3[0].logs_bucket : ""
}
