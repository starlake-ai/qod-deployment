terraform {
  required_providers {
    azurerm = {
      source = "hashicorp/azurerm"
    }
  }
}

# One NIC per fleet VM, with the static private address Terraform also renders
# into every VM's cloud-init (advertise host, QOD_INTERNAL_URL, HAProxy
# backends). No public IP: egress is the subnet's NAT gateway, client traffic
# arrives through the load balancer.
resource "azurerm_network_interface" "vm" {
  count               = length(var.private_ips)
  name                = "${var.name}-vm${count.index}-nic"
  location            = var.location
  resource_group_name = var.resource_group_name

  ip_configuration {
    name                          = "primary"
    subnet_id                     = var.subnet_id
    private_ip_address_allocation = "Static"
    private_ip_address            = var.private_ips[count.index]
  }
}

# custom_data reaches cloud-init as user data; the per-VM scripts differ by
# index and role.
resource "azurerm_linux_virtual_machine" "vm" {
  count                           = length(var.private_ips)
  name                            = "${var.name}-vm${count.index}"
  location                        = var.location
  resource_group_name             = var.resource_group_name
  size                            = var.vm_size
  admin_username                  = "ubuntu"
  disable_password_authentication = true
  network_interface_ids           = [azurerm_network_interface.vm[count.index].id]
  custom_data                     = base64encode(var.user_data[count.index])

  admin_ssh_key {
    username   = "ubuntu"
    public_key = var.ssh_public_key
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Premium_LRS"
    disk_size_gb         = 30
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "ubuntu-24_04-lts"
    sku       = "server"
    version   = "latest"
  }

  # A fleet is upgraded one VM at a time (see the README), so an apply never
  # replaces VMs on its own: a changed script (qod_version, manager_count,
  # TLS material) or a newer Ubuntu image reaches a VM only when that VM is
  # replaced on purpose, with terraform apply -replace.
  lifecycle {
    ignore_changes = [custom_data]
  }
}
