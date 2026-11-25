variable "name" {
  description = "Name prefix"
  type        = string
}

variable "flavor" {
  description = "Flavor name of every fleet VM"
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
  description = "Security group of every fleet VM"
  type        = string
}

variable "network_openstack_id" {
  description = "Private network (regional OpenStack id)"
  type        = string
}

variable "ips" {
  description = "Fixed private IPv4 of each VM, in VM index order"
  type        = list(string)
}

variable "user_data" {
  description = "Rendered cloud-init of each VM, in VM index order"
  type        = list(string)
  sensitive   = true
}
