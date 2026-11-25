variable "name" {
  description = "Name prefix"
  type        = string
}

variable "network_id" {
  description = "VPC the rules apply to"
  type        = string
}

variable "subnet_cidr" {
  description = "Subnet holding every fleet VM (source of internal traffic)"
  type        = string
}

variable "target_tag" {
  description = "Network tag of every fleet VM"
  type        = string
}

variable "manager_tag" {
  description = "Network tag of the manager VMs, the load balancer's backends"
  type        = string
}

variable "operator_cidr" {
  description = "CIDR allowed to reach REST/UI through the load balancer when rest_ui_public"
  type        = string
}

variable "flightsql_allowed_cidrs" {
  description = "CIDRs allowed to reach FlightSQL (31338) and the DuckDB front door (9494). Empty = closed."
  type        = list(string)
}

variable "rest_ui_public" {
  description = "Whether REST/UI (20900) is opened to operator_cidr"
  type        = bool
}
