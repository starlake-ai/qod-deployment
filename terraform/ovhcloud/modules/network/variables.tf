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
