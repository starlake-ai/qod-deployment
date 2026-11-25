variable "name" {
  type = string
}

variable "vpc_id" {
  type = string
}

variable "operator_cidr" {
  description = "CIDR allowed SSH access"
  type        = string
}

variable "public_ingress" {
  description = "true: SSH from operator_cidr, REST/UI and FlightSQL from anywhere. false: all three from private_ingress_cidrs only."
  type        = bool
  default     = true
}

variable "private_ingress_cidrs" {
  description = "Source CIDRs for SSH, REST/UI and FlightSQL when public_ingress = false (the VPC CIDR plus VPN/peering ranges)"
  type        = list(string)
  default     = []
}
