output "client_rule_ids" {
  description = "Client ingress rule (empty while flightsql_allowed_cidrs is empty)"
  value       = google_compute_firewall.clients[*].id
}

output "rest_ui_rule_ids" {
  description = "REST/UI ingress rule (empty unless rest_ui_public)"
  value       = google_compute_firewall.rest_ui[*].id
}
