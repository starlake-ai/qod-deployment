output "nic_ids" {
  description = "NIC id of each VM, in VM index order"
  value       = azurerm_network_interface.vm[*].id
}

output "ip_configuration_name" {
  description = "Name of the NICs' IP configuration (load balancer associations need it)"
  value       = "primary"
}

output "vm_ids" {
  value = azurerm_linux_virtual_machine.vm[*].id
}

output "private_ips" {
  value = azurerm_network_interface.vm[*].private_ip_address
}
