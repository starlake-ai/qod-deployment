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
  description = "Network tag the VM firewall rules apply to. Required with vm_firewall."
  type        = string
  default     = ""
}

variable "operator_cidr" {
  description = "CIDR allowed to reach SSH (22) and, when rest_ui_public, REST/UI (20900). Required with vm_firewall."
  type        = string
  default     = ""
}

variable "flightsql_allowed_cidrs" {
  description = "CIDRs allowed to reach FlightSQL (31338). Empty = no rule, closed."
  type        = list(string)
  default     = []
}

variable "rest_ui_public" {
  description = "Whether REST/UI (20900) is opened to operator_cidr"
  type        = bool
  default     = false
}

variable "vm_firewall" {
  description = "Create the VM ingress rules on target_tag (SSH, FlightSQL, REST/UI). False for GKE, which writes its own node, load balancer and health-check rules."
  type        = bool
  default     = true
}

variable "secondary_ranges" {
  description = "Subnet secondary ranges by name, for GKE Pods and Services, for example { pods = \"10.20.0.0/14\", services = \"10.24.0.0/20\" }. Empty: none."
  type        = map(string)
  default     = {}

  validation {
    condition     = alltrue([for c in values(var.secondary_ranges) : can(cidrhost(c, 0))])
    error_message = "Every secondary_ranges value must be a CIDR such as 10.20.0.0/14."
  }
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
