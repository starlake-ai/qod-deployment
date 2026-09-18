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
