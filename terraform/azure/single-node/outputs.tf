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

output "resource_group" {
  description = "Resource group holding the whole deployment"
  value       = azurerm_resource_group.this.name
}

output "manager_public_ip" {
  description = "Static public IP of the manager VM; null in private network mode"
  value       = module.instance.public_ip
}

output "manager_private_ip" {
  description = "Private IP of the manager VM in the VNet"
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
  description = "Flexible Server FQDN (private access, resolves inside the VNet only); 127.0.0.1 on the VM when postgres_mode = local"
  value       = local.managed_pg ? module.postgres[0].host : "127.0.0.1"
}

output "pg_port" {
  value = local.managed_pg ? module.postgres[0].port : 5432
}

output "storage_account" {
  description = "Storage account holding the DuckLake container; null when ducklake_storage = local"
  value       = local.use_s3 ? module.storage[0].account_name : null
}

output "ducklake_container" {
  description = "Blob container with the DuckLake data (az://<container>/...); null when ducklake_storage = local"
  value       = local.use_s3 ? module.storage[0].container : null
}

output "data_disk_id" {
  description = "Persistent managed disk holding local data (mounted at /srv/qod-data); null when neither local mode is used"
  value       = module.instance.data_disk_id
}

output "vm_id" {
  value = module.instance.vm_id
}

# Deliberately NO admin_password / api_key / storage connection string /
# PostgreSQL password outputs (SR-6). Read them on the host instead:
#   ssh ubuntu@<ip> sudo grep QOD_API_KEY /etc/quack-on-demand.env
