variable "name" {
  description = "Name prefix"
  type        = string
}

variable "location" {
  description = "Azure region"
  type        = string
}

variable "resource_group_name" {
  description = "Resource group"
  type        = string
}

variable "public" {
  description = "true: public frontend (Standard static public IP). false: private frontend in subnet_id."
  type        = bool
}

variable "subnet_id" {
  description = "Subnet of the private frontend (private mode)"
  type        = string
}

variable "private_frontend_ip" {
  description = "Static private frontend address (private mode)"
  type        = string
}

variable "manager_count" {
  description = "How many NICs of manager_nic_ids join the backend pool (a plain number: count cannot depend on ids unknown until apply)"
  type        = number
}

variable "manager_nic_ids" {
  description = "NIC ids of the manager VMs, manager 0 first"
  type        = list(string)
}

variable "ip_configuration_name" {
  description = "IP configuration name on those NICs"
  type        = string
}

variable "rest_ui_public" {
  description = "Also balance REST/UI (20900)"
  type        = bool
}
