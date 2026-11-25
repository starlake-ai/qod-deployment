terraform {
  required_providers {
    azurerm = {
      source = "hashicorp/azurerm"
    }
  }
}

# Public mode only: a static Standard public IP, the VM's only egress and its
# client address. Private mode: no public IP; egress through the NAT gateway.
resource "azurerm_public_ip" "vm" {
  count               = var.public ? 1 : 0
  name                = "${var.name}-vm-ip"
  location            = var.location
  resource_group_name = var.resource_group_name
  allocation_method   = "Static"
  sku                 = "Standard"
}

resource "azurerm_network_interface" "vm" {
  name                = "${var.name}-vm-nic"
  location            = var.location
  resource_group_name = var.resource_group_name

  ip_configuration {
    name                          = "primary"
    subnet_id                     = var.subnet_id
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id          = var.public ? azurerm_public_ip.vm[0].id : null
  }
}

# custom_data reaches cloud-init as user data. A change to it replaces the VM.
resource "azurerm_linux_virtual_machine" "qod" {
  name                            = "${var.name}-manager"
  location                        = var.location
  resource_group_name             = var.resource_group_name
  size                            = var.vm_size
  admin_username                  = "ubuntu"
  disable_password_authentication = true
  network_interface_ids           = [azurerm_network_interface.vm.id]
  custom_data                     = base64encode(var.user_data)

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
}

# Persistent data disk for the local modes. A resource of its own, not an
# inline VM disk, so a VM replacement (new cloud-init, new size) reattaches
# the same data. cloud-init formats it only when it carries no filesystem.
# Both resources are gated by a plain bool: count cannot depend on an id that
# is unknown until apply.
resource "azurerm_managed_disk" "data" {
  count                = var.attach_data_volume ? 1 : 0
  name                 = "${var.name}-data"
  location             = var.location
  resource_group_name  = var.resource_group_name
  create_option        = "Empty"
  disk_size_gb         = var.data_disk_size_gb
  storage_account_type = var.data_disk_type
}

# LUN 0: cloud-init waits for /dev/disk/azure/scsi1/lun0 (or
# /dev/disk/azure/data/by-lun/0 on NVMe-controller sizes).
resource "azurerm_virtual_machine_data_disk_attachment" "data" {
  count              = var.attach_data_volume ? 1 : 0
  managed_disk_id    = azurerm_managed_disk.data[0].id
  virtual_machine_id = azurerm_linux_virtual_machine.qod.id
  lun                = 0
  caching            = "None"
}
