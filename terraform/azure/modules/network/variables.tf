variable "name" {
  description = "Name prefix"
  type        = string
}

variable "location" {
  description = "Azure region"
  type        = string
}

variable "resource_group_name" {
  description = "Resource group holding every resource of the stack"
  type        = string
}

variable "vnet_cidr" {
  description = "VNet address space; the VM subnet is its /24 number 1, the PostgreSQL subnet number 2"
  type        = string
}

variable "enable_postgres_subnet" {
  description = "Create the subnet delegated to PostgreSQL Flexible Server (postgres_mode = managed)"
  type        = bool
}

variable "enable_nat" {
  description = "Create a NAT gateway for the VM subnet (network_mode = private)"
  type        = bool
}

variable "operator_cidr" {
  description = "CIDR allowed to reach SSH (22) and, when rest_ui_public, REST/UI (20900)"
  type        = string
}

variable "flightsql_allowed_cidrs" {
  description = "CIDRs allowed to reach FlightSQL (31338). Empty = closed."
  type        = list(string)
}

variable "rest_ui_public" {
  description = "Whether REST/UI (20900) is opened to operator_cidr"
  type        = bool
}

variable "open_duckdb_port" {
  description = "Also open the DuckDB quack: port (9494) to flightsql_allowed_cidrs (fleet stacks)"
  type        = bool
  default     = false
}

variable "vm_subnet_ports" {
  description = "TCP ports the VMs of the VM subnet may reach each other on (fleet stacks). Empty: no traffic between VMs."
  type        = list(string)
  default     = []
}
