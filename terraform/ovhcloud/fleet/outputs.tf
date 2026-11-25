output "setup" {
  description = "The fleet shape this stack was applied with"
  value = {
    network_mode  = var.network_mode
    worker_count  = var.worker_count
    manager_count = var.manager_count
  }
}

output "lb_address" {
  description = "Load balancer address: a floating IP in public mode, the private VIP in private mode"
  value       = module.lb.address
}

output "flightsql_endpoint" {
  description = "Arrow FlightSQL (TLS) through the load balancer; the listener exists only once flightsql_allowed_cidrs lists a range"
  value       = "${module.lb.address}:31338"
}

output "duckdb_endpoint" {
  description = "DuckDB quack: front door through the load balancer (same condition as FlightSQL)"
  value       = "quack:${module.lb.address}:9494"
}

output "rest_ui" {
  description = "REST/UI: the load balancer listener when rest_ui_public, else an SSH tunnel to manager 0"
  value       = var.rest_ui_public ? "http://${module.lb.address}:20900" : "ssh -L 20900:localhost:20900 ubuntu@${module.lb.address}  ->  http://localhost:20900"
}

output "ssh_manager0" {
  description = "SSH to manager 0 through the load balancer's port 22; other VMs: ssh -J ubuntu@<lb_address> ubuntu@<ip>"
  value       = "ssh ubuntu@${module.lb.address}"
}

output "manager_ips" {
  description = "Private IPv4 of the manager VMs"
  value       = local.manager_ips
}

output "worker_ips" {
  description = "Private IPv4 of every fleet VM (all run a worker)"
  value       = local.vm_ips
}

output "pg_host" {
  description = "Managed PostgreSQL DNS name (private network only)"
  value       = module.postgres.host
}

output "pg_port" {
  value = module.postgres.port
}

output "ducklake_bucket" {
  value = module.s3.bucket
}

output "s3_endpoint" {
  value = module.s3.endpoint
}

# Deliberately NO admin_password / join token / S3 credential
# outputs (SR-6). Read them on a manager:
#   sudo cat /etc/quack-on-demand.env

output "tls_cert_pem" {
  description = "The managers' certificate (public). Self-signed by default: pin it in DuckDB with ssl_fingerprint (see the README)."
  value       = nonsensitive(local.tls_cert_pem) # a certificate is public; only the variable carrying it is marked sensitive
}
