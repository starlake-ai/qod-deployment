output "address" {
  description = "Client address of the fleet"
  value       = google_compute_address.lb.address
}

output "scheme" {
  description = "EXTERNAL (public) or INTERNAL (private)"
  value       = local.scheme
}

output "ports" {
  description = "Ports the load balancer forwards to the managers"
  value       = local.ports
}
