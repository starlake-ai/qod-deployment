variable "name" {
  description = "Name prefix"
  type        = string
}

variable "region" {
  description = "Region of the load balancer"
  type        = string
}

variable "zone" {
  description = "Zone of the manager VMs"
  type        = string
}

variable "network_id" {
  description = "VPC of the fleet"
  type        = string
}

variable "subnet_id" {
  description = "Subnet of the fleet (internal load balancer address)"
  type        = string
}

variable "public" {
  description = "true: external passthrough NLB with a regional external IP. false: internal passthrough NLB."
  type        = bool
}

variable "internal_ip" {
  description = "Fixed internal address of the load balancer in private mode"
  type        = string
}

variable "rest_ui_public" {
  description = "Also forward REST/UI (20900)"
  type        = bool
}

variable "manager_self_links" {
  description = "The manager VMs behind the load balancer"
  type        = list(string)
}
