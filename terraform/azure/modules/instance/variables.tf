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
  description = "VM subnet"
  type        = string
}

variable "vm_size" {
  description = "VM size"
  type        = string
}

variable "ssh_public_key" {
  description = "SSH public key material for the ubuntu login user"
  type        = string
}

variable "public" {
  description = "true: static Standard public IP on the NIC. false: private IP only."
  type        = bool
  default     = true
}

variable "attach_data_volume" {
  description = "Create and attach the persistent data disk (a plain bool, see main.tf)"
  type        = bool
  default     = false
}

variable "data_disk_size_gb" {
  description = "Data disk size in GB"
  type        = number
}

variable "data_disk_type" {
  description = "Data disk storage type (Premium_LRS, StandardSSD_LRS, PremiumV2_LRS...)"
  type        = string
}

variable "user_data" {
  description = "Rendered cloud-init script"
  type        = string
}
