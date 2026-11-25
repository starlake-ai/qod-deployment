output "account_name" {
  value = azurerm_storage_account.ducklake.name
}

output "container" {
  value = azurerm_storage_container.ducklake.name
}

output "connection_string" {
  description = "Account connection string (QOD_AZURE_CONNECTION_STRING)"
  value       = azurerm_storage_account.ducklake.primary_connection_string
  sensitive   = true
}
