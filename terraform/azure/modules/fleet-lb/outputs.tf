output "address" {
  description = "Client address: the public IP, or the private frontend IP in private mode"
  value       = var.public ? azurerm_public_ip.lb[0].ip_address : var.private_frontend_ip
}

output "lb_id" {
  value = azurerm_lb.this.id
}

output "public_ip_ids" {
  description = "Public IP id of the frontend (one element in public mode, empty otherwise)"
  value       = azurerm_public_ip.lb[*].id
}

output "rule_names" {
  description = "Load-balancing rules created (flightsql, duckdb, and rest when rest_ui_public)"
  value       = keys(azurerm_lb_rule.clients)
}
