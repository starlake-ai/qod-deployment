variable "name" {
  description = "Name prefix (sanitized to lowercase letters and digits for the account name)"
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
