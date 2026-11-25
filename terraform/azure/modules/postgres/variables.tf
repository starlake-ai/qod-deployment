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

variable "vnet_id" {
  description = "VNet the private DNS zone is linked to"
  type        = string
}

variable "subnet_id" {
  description = "Subnet delegated to Microsoft.DBforPostgreSQL/flexibleServers"
  type        = string
}

variable "pg_version" {
  description = "PostgreSQL major version"
  type        = string
}

variable "sku_name" {
  description = "Flexible Server SKU (e.g. B_Standard_B1ms, B_Standard_B2s, GP_Standard_D2ds_v5)"
  type        = string
}

variable "storage_mb" {
  description = "Server storage in MB"
  type        = number
}
