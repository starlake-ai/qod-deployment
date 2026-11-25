output "vnet_id" {
  value = azurerm_virtual_network.this.id
}

output "vm_subnet_id" {
  value = azurerm_subnet.vm.id
}

output "postgres_subnet_id" {
  description = "Delegated PostgreSQL subnet; null when postgres_mode = local"
  value       = var.enable_postgres_subnet ? azurerm_subnet.postgres[0].id : null
}

output "nat_gateway_ids" {
  description = "NAT gateway id (one element in private network mode, empty otherwise)"
  value       = azurerm_nat_gateway.this[*].id
}

output "vm_subnet_cidr" {
  description = "CIDR of the VM subnet (fleet stacks derive static VM addresses from it)"
  value       = local.vm_subnet_cidr
}
