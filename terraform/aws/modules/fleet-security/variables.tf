variable "name" {
  type = string
}

variable "vpc_id" {
  type = string
}

variable "vpc_cidr" {
  description = "VPC CIDR: source of NLB health checks and fleet-internal traffic"
  type        = string
}

variable "operator_cidr" {
  description = "CIDR allowed to SSH (and to reach REST/UI when rest_ui_public)"
  type        = string
}

variable "flightsql_allowed_cidrs" {
  description = "CIDRs allowed to reach FlightSQL (31338) and DuckDB quack: (9494). Empty = closed."
  type        = list(string)
}

variable "rest_ui_public" {
  description = "Open REST/UI (20900) to operator_cidr"
  type        = bool
}
