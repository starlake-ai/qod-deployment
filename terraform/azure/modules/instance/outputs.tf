output "public_ip" {
  description = "Static public IP, null in private network mode"
  value       = var.public ? azurerm_public_ip.vm[0].ip_address : null
}

output "private_ip" {
  value = azurerm_network_interface.vm.private_ip_address
}

output "vm_id" {
  value = azurerm_linux_virtual_machine.qod.id
}

output "data_disk_id" {
  description = "Persistent data disk; null when no local mode is used"
  value       = var.attach_data_volume ? azurerm_managed_disk.data[0].id : null
}
