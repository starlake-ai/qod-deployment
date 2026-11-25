variable "name" {
  description = "Name prefix"
  type        = string
}

variable "flavor" {
  description = "Octavia flavor name (OVH: small, medium, large, xl)"
  type        = string
}

variable "network_openstack_id" {
  description = "Private network (regional OpenStack id)"
  type        = string
}

variable "subnet_id" {
  description = "Private subnet id"
  type        = string
}

variable "vip_address" {
  description = "Fixed private address of the load balancer"
  type        = string
}

variable "manager_ips" {
  description = "Private IPv4 of every manager VM"
  type        = list(string)
}

variable "flightsql_allowed_cidrs" {
  description = "Client ranges for 31338 and 9494; empty = no such listener"
  type        = list(string)
}

variable "operator_cidr" {
  description = "Source range for SSH (22) and, when rest_ui_public, REST/UI (20900)"
  type        = string
}

variable "rest_ui_public" {
  description = "Add the 20900 listener"
  type        = bool
}

variable "public" {
  description = "Attach a floating IP from Ext-Net to the VIP"
  type        = bool
}
