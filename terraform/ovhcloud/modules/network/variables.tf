variable "service_name" {
  description = "OVHcloud Public Cloud project ID"
  type        = string
}

variable "region" {
  description = "Public Cloud region (e.g. GRA11)"
  type        = string
}

variable "name" {
  description = "Name prefix"
  type        = string
}

variable "cidr" {
  description = "Private subnet CIDR"
  type        = string
}

variable "enable_gateway" {
  description = "Give the subnet a gateway IP and create a Public Cloud Gateway (SNAT egress) for a VM with no public IP"
  type        = bool
  default     = false
}

variable "gateway_model" {
  description = "Public Cloud Gateway size (s, m, l)"
  type        = string
  default     = "s"
}

variable "vlan_id" {
  description = "vRack VLAN of the private network; two stacks in one project need different values"
  type        = number
  default     = 142
}

variable "dhcp_pool_start" {
  description = "First DHCP-assigned address of the subnet; empty = the whole subnet"
  type        = string
  default     = ""
}

variable "dhcp_pool_end" {
  description = "Last DHCP-assigned address of the subnet (with dhcp_pool_start)"
  type        = string
  default     = ""
}
