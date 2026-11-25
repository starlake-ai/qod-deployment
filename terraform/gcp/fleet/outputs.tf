locals {
  manager0 = "${module.fleet_vm.names[0]} --zone ${local.zone}"
}

output "setup" {
  description = "The topology this stack was applied with"
  value = {
    network_mode  = var.network_mode
    worker_count  = var.worker_count
    manager_count = var.manager_count
  }
}

output "lb_address" {
  description = "Client address of the fleet: a regional external IP (public) or an internal IP (private)"
  value       = module.fleet_lb.address
}

output "flightsql_endpoint" {
  description = "Arrow FlightSQL edge (TLS), load balanced over the managers"
  value       = "${module.fleet_lb.address}:31338"
}

output "duckdb_endpoint" {
  description = "DuckDB front door: ATTACH 'quack:<this>'"
  value       = "quack:${module.fleet_lb.address}:9494"
}

output "rest_ui" {
  description = "REST/UI: through the load balancer when rest_ui_public, else an IAP SSH tunnel to manager 0"
  value = (var.rest_ui_public
    ? "http://${module.fleet_lb.address}:20900"
    : "gcloud compute ssh ubuntu@${local.manager0} --tunnel-through-iap -- -N -L 20900:localhost:20900  ->  http://localhost:20900"
  )
}

output "ssh_manager0" {
  description = "SSH to manager 0 (IAP); other VMs: same command with their name"
  value       = "gcloud compute ssh ubuntu@${local.manager0} --tunnel-through-iap"
}

output "vm_names" {
  description = "Every fleet VM, managers first"
  value       = module.fleet_vm.names
}

output "manager_ips" {
  description = "Internal IPs of the manager VMs"
  value       = local.manager_ips
}

output "worker_ips" {
  description = "Internal IPs of every fleet VM (each runs a worker)"
  value       = local.vm_ips
}

output "pg_host" {
  description = "Cloud SQL private IP (no public endpoint exists)"
  value       = module.postgres.host
}

output "pg_port" {
  value = module.postgres.port
}

output "sql_instance_name" {
  value = module.postgres.instance_name
}

output "ducklake_bucket" {
  value = module.storage.bucket
}

# Deliberately NO admin_password / join token / HMAC / PostgreSQL
# outputs (SR-6, AC-8). Read them on a manager instead:
#   sudo cat /etc/quack-on-demand.env

output "tls_cert_pem" {
  description = "The managers' certificate (public). Self-signed by default: pin it in DuckDB with ssl_fingerprint (see the README)."
  value       = nonsensitive(local.tls_cert_pem) # a certificate is public; only the variable carrying it is marked sensitive
}
