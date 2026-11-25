variable "name" {
  description = "Name prefix"
  type        = string
}

variable "flavor" {
  description = "Flavor name (FR-5)"
  type        = string
}

variable "image_name" {
  description = "Glance image name"
  type        = string
}

variable "ssh_public_key" {
  description = "SSH public key material"
  type        = string
}

variable "secgroup_name" {
  description = "Security group to attach (the ONLY group: not default)"
  type        = string
}

variable "network_openstack_id" {
  description = "Private network (regional OpenStack id) for the DB-facing NIC"
  type        = string
}

variable "user_data" {
  description = "Rendered cloud-init script"
  type        = string
}

variable "public" {
  description = "true: Ext-Net NIC with a public IP plus the private NIC. false: private NIC only."
  type        = bool
  default     = true
}

variable "attach_data_volume" {
  description = "Attach data_volume_id (a plain bool: count cannot depend on the id, which is unknown until apply)"
  type        = bool
  default     = false
}

variable "data_volume_id" {
  description = "Block Storage volume to attach for local data; empty for none"
  type        = string
  default     = ""
}
