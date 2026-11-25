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

variable "flightsql_allowed_cidrs" {
  description = "Source CIDRs for FlightSQL (31338) when public_ingress = true; empty opens nothing"
  type        = list(string)
  default     = []
}

variable "rest_ui_public" {
  description = "Open REST/UI (20900) to operator_cidr when public_ingress = true"
  type        = bool
  default     = false
}

variable "public_ingress" {
  description = "true: SSH from operator_cidr, FlightSQL from flightsql_allowed_cidrs, REST/UI from operator_cidr when rest_ui_public. false: all three from private_ingress_cidrs only."
  type        = bool
  default     = true
}

variable "private_ingress_cidrs" {
  description = "Source CIDRs for SSH, REST/UI and FlightSQL when public_ingress = false (the VPC CIDR plus VPN/peering ranges)"
  type        = list(string)
  default     = []
}
