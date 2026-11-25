variable "name" {
  description = "Name prefix"
  type        = string
}

variable "flightsql_allowed_cidrs" {
  description = "CIDRs allowed to reach FlightSQL (31338). Empty = closed."
  type        = list(string)
}

variable "operator_cidr" {
  description = "CIDR allowed to reach SSH (22) and, when rest_ui_public, REST/UI (20900)"
  type        = string
}

variable "rest_ui_public" {
  description = "Whether REST/UI (20900) is opened to operator_cidr"
  type        = bool
}
