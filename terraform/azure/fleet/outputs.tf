locals {
  lb_address = module.lb.address
}

output "setup" {
  description = "The topology this stack was applied with"
  value = {
    network_mode  = var.network_mode
    worker_count  = var.worker_count
    manager_count = var.manager_count
  }
}

output "resource_group" {
  description = "Resource group holding the whole fleet"
  value       = azurerm_resource_group.this.name
}

output "lb_address" {
  description = "Client address of the fleet: the load balancer's static public IP, or its private frontend IP in private network mode"
  value       = local.lb_address
}

output "flightsql_endpoint" {
  description = "Arrow FlightSQL edge (TLS), balanced across the managers"
  value       = "${local.lb_address}:31338"
}

output "duckdb_endpoint" {
  description = "DuckDB quack: front door (port 9494), balanced across the managers: ATTACH 'quack:<this>'"
  value       = "quack:${local.lb_address}"
}

output "rest_ui" {
  description = "REST/UI: the load balancer URL when rest_ui_public, otherwise the SSH tunnel through manager 0 (SR-3)"
  value       = var.rest_ui_public ? "http://${local.lb_address}:20900" : "ssh -L 20900:localhost:20900 ubuntu@${local.lb_address}  ->  http://localhost:20900"
}

output "ssh_manager0" {
  description = "SSH to manager 0 (load balancer port 22). Other VMs: ssh -J ubuntu@<lb_address> ubuntu@<private ip>"
  value       = "ssh ubuntu@${local.lb_address}"
}

output "manager_ips" {
  description = "Private IPs of the manager VMs (manager 0 first)"
  value       = local.manager_ips
}

output "worker_ips" {
  description = "Private IPs of every fleet VM (each runs a worker; the first manager_count also run a manager)"
  value       = local.vm_ips
}

output "pg_host" {
  description = "Flexible Server FQDN (private access, resolves inside the VNet only)"
  value       = module.postgres.host
}

output "pg_port" {
  value = module.postgres.port
}

output "storage_account" {
  description = "Storage account holding the DuckLake container"
  value       = module.storage.account_name
}

output "ducklake_container" {
  description = "Blob container with the DuckLake data (az://<container>/qod)"
  value       = module.storage.container
}

# Deliberately NO admin_password / join token / storage connection
# string / PostgreSQL password outputs (SR-6). Read them on a manager:
#   ssh ubuntu@<lb_address> sudo cat /etc/quack-on-demand.env

output "tls_cert_pem" {
  description = "The managers' certificate (public). Self-signed by default: pin it in DuckDB with ssl_fingerprint (see the README)."
  value       = nonsensitive(local.tls_cert_pem) # a certificate is public; only the variable carrying it is marked sensitive
}
