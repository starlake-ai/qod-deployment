locals {
  # The address clients use: the public IP, or the private IP in private mode.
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
  description = "Public IPv4 of the manager VM (Ext-Net, directly routed); null in private network mode"
  value       = module.instance.public_ip
}

output "manager_private_ip" {
  description = "IPv4 of the manager VM on the private network"
  value       = module.instance.private_ip
}

output "flightsql_endpoint" {
  description = "Arrow FlightSQL edge (TLS)"
  value       = "${local.manager_host}:31338"
}

output "rest_ui_tunnel" {
  description = "REST/UI is not public by default (SR-3); reach it through this tunnel"
  value       = "ssh -L 20900:localhost:20900 ubuntu@${local.manager_host}  ->  http://localhost:20900"
}

output "pg_host" {
  description = "Managed PostgreSQL DNS name (private network only); 127.0.0.1 on the VM when postgres_mode = local"
  value       = local.managed_pg ? module.postgres[0].host : "127.0.0.1"
}

output "pg_port" {
  value = local.managed_pg ? module.postgres[0].port : 5432
}

output "pg_cluster_id" {
  description = "Managed PostgreSQL cluster id; null when postgres_mode = local"
  value       = local.managed_pg ? module.postgres[0].cluster_id : null
}

output "ducklake_bucket" {
  description = "DuckLake bucket; null when ducklake_storage = local"
  value       = local.use_s3 ? module.s3[0].bucket : null
}

output "s3_endpoint" {
  value = local.use_s3 ? module.s3[0].endpoint : null
}

output "data_volume_id" {
  description = "Persistent Block Storage volume holding local data (mounted at /srv/qod-data); null when neither local mode is used"
  value       = local.data_volume ? module.volume[0].id : null
}

output "instance_id" {
  value = module.instance.instance_id
}

# Deliberately NO admin_password / api_key / S3 credential / local PG
# password outputs (SR-6, AC-8). Read them on the host instead:
#   ssh ubuntu@<ip> sudo grep QOD_API_KEY /etc/quack-on-demand.env
