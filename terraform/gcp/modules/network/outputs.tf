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

output "psa_cidr" {
  description = "Range reserved for Private Service Access (Cloud SQL private IPs are in it), or null without PSA"
  value       = var.enable_psa ? "${google_compute_global_address.psa[0].address}/${google_compute_global_address.psa[0].prefix_length}" : null
}

output "firewall_rule_ids" {
  description = "VM ingress rules this module created (empty with vm_firewall = false)"
  value       = concat(google_compute_firewall.ssh[*].id, google_compute_firewall.flightsql[*].id, google_compute_firewall.rest_ui[*].id)
}

output "subnet_secondary_ranges" {
  description = "Secondary ranges of the subnet, by name"
  value       = { for r in google_compute_subnetwork.subnet.secondary_ip_range : r.range_name => r.ip_cidr_range }
}
