output "network_id" {
  value = google_compute_network.vpc.id
}

output "subnet_id" {
  value = google_compute_subnetwork.subnet.id
}

# What Cloud SQL attaches to. It depends on the peering so the SQL instance is
# only created once Private Service Access exists.
output "sql_private_network" {
  value      = google_compute_network.vpc.id
  depends_on = [google_service_networking_connection.psa]
}

output "nat_ids" {
  description = "Cloud NAT id (one element in private network mode, empty otherwise)"
  value       = google_compute_router_nat.nat[*].id
}

output "psa_connection_ids" {
  description = "Private Service Access connection (one element with managed PostgreSQL)"
  value       = google_service_networking_connection.psa[*].id
}
