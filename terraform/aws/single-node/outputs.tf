locals {
  # The address clients use: the Elastic IP, or the private IP in private mode.
  manager_host = local.public ? module.instance.public_ip : module.instance.private_ip
}

output "setup" {
  description = "The setup options this stack was applied with"
  value = {
    ducklake_storage = var.ducklake_storage
    postgres_mode    = var.postgres_mode
    network_mode     = var.network_mode
  }
}

output "manager_public_ip" {
  description = "Elastic IP of the manager VM; null in private network mode"
  value       = module.instance.public_ip
}

output "manager_private_ip" {
  description = "Private IP of the manager VM (the client address in private network mode)"
  value       = module.instance.private_ip
}

output "rest_ui_url" {
  description = "REST + UI endpoint (plain HTTP; only the FlightSQL edge is TLS)"
  value       = "http://${local.manager_host}:20900"
}

output "flightsql_endpoint" {
  description = "Arrow FlightSQL edge (TLS)"
  value       = "${local.manager_host}:31338"
}

output "rds_host" {
  description = "RDS endpoint; null when postgres_mode = local (PostgreSQL then runs on the instance at 127.0.0.1:5432)"
  value       = local.managed_pg ? module.rds[0].host : null
}

output "ducklake_storage" {
  description = "Where DuckLake parquet data lives (local = persistent EBS volume, s3 = bucket)"
  value       = var.ducklake_storage
}

output "ducklake_bucket" {
  description = "S3 bucket for DuckLake data (null when ducklake_storage = local)"
  value       = local.use_s3 ? module.s3[0].bucket : null
}

output "data_volume_id" {
  description = "Persistent EBS volume mounted at /srv/qod-data (null when neither local mode is used)"
  value       = local.data_volume ? module.data_volume[0].id : null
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
  value = local.use_s3 ? module.s3[0].logs_bucket : ""
}
