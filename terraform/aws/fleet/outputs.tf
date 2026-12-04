output "setup" {
  description = "Topology this stack was applied with"
  value = {
    network_mode  = var.network_mode
    worker_count  = var.worker_count
    manager_count = var.manager_count
  }
}

output "lb_address" {
  description = "NLB DNS name: the one address clients use (internal in private mode)"
  value       = module.nlb.dns_name
}

output "lb_internal" {
  value = module.nlb.internal
}

output "lb_client_ports" {
  description = "Client listener ports on the NLB"
  value       = module.nlb.client_ports
}

output "flightsql_endpoint" {
  description = "Arrow FlightSQL (TLS) through the NLB"
  value       = "${module.nlb.dns_name}:31338"
}

output "duckdb_endpoint" {
  description = "DuckDB quack: front door through the NLB (port 9494)"
  value       = "quack:${module.nlb.dns_name}"
}

output "rest_ui" {
  description = "REST/UI: the NLB URL when rest_ui_public, else an SSH tunnel to manager 0"
  value       = var.rest_ui_public ? "http://${module.nlb.dns_name}:20900" : "ssh -N -L 20900:localhost:20900 ubuntu@${module.nlb.dns_name}  ->  http://localhost:20900"
}

output "ssh_manager0" {
  description = "SSH to manager 0 through the NLB; other VMs: ssh -J ubuntu@<lb_address> ubuntu@<private ip>"
  value       = "ssh ubuntu@${module.nlb.dns_name}"
}

output "manager_ips" {
  description = "Private IPs of the manager VMs (VM index order)"
  value       = local.manager_ips
}

output "worker_ips" {
  description = "Private IPs of every fleet VM (all run a worker)"
  value       = local.vm_ips
}

output "pg_host" {
  value = module.rds.host
}

output "pg_port" {
  value = module.rds.port
}

output "ducklake_bucket" {
  value = module.s3.bucket
}

# Deliberately NO admin password, join token or S3/RDS credential
# outputs. Read them on a manager VM: sudo cat /etc/quack-on-demand.env

output "tls_cert_pem" {
  description = "The managers' certificate (public). Self-signed by default: pin it in DuckDB with ssl_fingerprint (see the README)."
  value       = nonsensitive(local.tls_cert_pem) # a certificate is public; only the variable carrying it is marked sensitive
}

output "runner_ip" {
  value = [for r in aws_instance.runner : r.private_ip]
}
