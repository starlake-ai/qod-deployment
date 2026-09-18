output "manager_public_ip" {
  description = "Public IPv4 of the manager VM (Ext-Net, directly routed)"
  value       = module.instance.public_ip
}

output "flightsql_endpoint" {
  description = "Arrow FlightSQL edge (TLS)"
  value       = "${module.instance.public_ip}:31338"
}

output "rest_ui_tunnel" {
  description = "REST/UI is not public by default (SR-3); reach it through this tunnel"
  value       = "ssh -L 20900:localhost:20900 ubuntu@${module.instance.public_ip}  ->  http://localhost:20900"
}

output "pg_host" {
  description = "Managed PostgreSQL DNS name (private network only)"
  value       = module.postgres.host
}

output "pg_port" {
  value = module.postgres.port
}

output "pg_cluster_id" {
  value = module.postgres.cluster_id
}

output "ducklake_bucket" {
  value = module.s3.bucket
}

output "s3_endpoint" {
  value = module.s3.endpoint
}

output "instance_id" {
  value = module.instance.instance_id
}

# Deliberately NO admin_password / api_key / S3 credential outputs (SR-6,
# AC-8). Operational retrieval path (documented in docs/operations.md):
#   ssh ubuntu@<ip> sudo grep QOD_API_KEY /etc/quack-on-demand.env
