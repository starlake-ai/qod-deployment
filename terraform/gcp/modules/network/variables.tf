variable "name" {
  description = "Name prefix"
  type        = string
}

variable "region" {
  description = "GCP region"
  type        = string
}

variable "cidr" {
  description = "Subnet CIDR"
  type        = string
}

variable "target_tag" {
  description = "Network tag the firewall rules apply to"
  type        = string
}

variable "operator_cidr" {
  description = "CIDR allowed to reach SSH (22) and, when rest_ui_public, REST/UI (20900)"
  type        = string
}

variable "flightsql_allowed_cidrs" {
  description = "CIDRs allowed to reach FlightSQL (31338). Empty = no rule, closed."
  type        = list(string)
}

variable "rest_ui_public" {
  description = "Whether REST/UI (20900) is opened to operator_cidr"
  type        = bool
}

variable "enable_nat" {
  description = "Create a Cloud Router + Cloud NAT for a VM with no external IP"
  type        = bool
  default     = false
}

variable "enable_psa" {
  description = "Create the Private Service Access peering Cloud SQL private IP needs"
  type        = bool
  default     = false
}
