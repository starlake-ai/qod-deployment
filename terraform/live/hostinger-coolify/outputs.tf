output "public_ip" {
  description = "Public IPv4 of the Coolify VPS"
  value       = hostinger_vps.coolify.ipv4_address
}

output "coolify_dashboard_url" {
  description = "Coolify onboarding/dashboard. UNAUTHENTICATED until the first account is created - open it immediately after apply, and restrict :8000 in the hPanel firewall."
  value       = "http://${hostinger_vps.coolify.ipv4_address}:8000"
}

output "flightsql_endpoint" {
  description = "Arrow FlightSQL edge once the quack resource is deployed (Direct approach)"
  value       = "${hostinger_vps.coolify.ipv4_address}:31338"
}

output "ssh" {
  description = "SSH into the VPS"
  value       = "ssh root@${hostinger_vps.coolify.ipv4_address}"
}

output "ui_fqdn" {
  description = "UI domain (when dns_zone is set)"
  value       = var.dns_zone != "" ? "${var.ui_dns_name}.${var.dns_zone}" : null
}

output "flight_fqdn" {
  description = "FlightSQL domain (when dns_zone is set)"
  value       = var.dns_zone != "" ? "${var.flight_dns_name}.${var.dns_zone}" : null
}
