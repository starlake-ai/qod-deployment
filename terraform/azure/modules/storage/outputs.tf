output "account_name" {
  value = azurerm_storage_account.ducklake.name
}

output "account_id" {
  description = "Storage account resource id"
  value       = azurerm_storage_account.ducklake.id
}

output "container" {
  value = azurerm_storage_container.ducklake.name
}

output "container_id" {
  description = "Container resource id (the scope of a container-level role assignment)"
  value       = azurerm_storage_container.ducklake.id
}

output "connection_string" {
  description = "Account connection string (QOD_AZURE_CONNECTION_STRING). Null when shared_access_key_enabled is false."
  value       = var.shared_access_key_enabled ? azurerm_storage_account.ducklake.primary_connection_string : null
  sensitive   = true
}
