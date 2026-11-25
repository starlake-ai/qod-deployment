output "host" {
  description = "Server FQDN, resolved through the private DNS zone inside the VNet"
  value       = azurerm_postgresql_flexible_server.pg.fqdn
}

output "port" {
  value = 5432
}

output "username" {
  value = azurerm_postgresql_flexible_server.pg.administrator_login
}

output "password" {
  value     = random_password.admin.result
  sensitive = true
}

output "server_id" {
  value = azurerm_postgresql_flexible_server.pg.id
}
