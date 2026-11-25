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

output "nsg_rule_names" {
  description = "Names of the custom inbound rules on the VM subnet's NSG"
  value = concat(
    [azurerm_network_security_rule.ssh.name, azurerm_network_security_rule.deny_vnet.name],
    azurerm_network_security_rule.vm_subnet[*].name,
  )
}
