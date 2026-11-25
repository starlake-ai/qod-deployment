variable "name" {
  description = "Name prefix"
  type        = string
}

variable "location" {
  description = "Azure region"
  type        = string
}

variable "resource_group_name" {
  description = "Resource group"
  type        = string
}

variable "subnet_id" {
  description = "VM subnet (behind the NAT gateway)"
  type        = string
}

variable "private_ips" {
  description = "Static private IP of each VM, in VM index order (managers first)"
  type        = list(string)
}

variable "user_data" {
  description = "Rendered cloud-init script of each VM, same order as private_ips"
  type        = list(string)
}

variable "vm_size" {
  description = "VM size, the same for every VM"
  type        = string
}

variable "ssh_public_key" {
  description = "SSH public key material for the ubuntu login user"
  type        = string
}
