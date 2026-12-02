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

variable "tier" {
  description = "\"standard\" (StorageV2, Standard) or \"high_performance\" (BlockBlobStorage, Premium: lower latency, higher price per GB, no access tiers)."
  type        = string
  default     = "standard"

  validation {
    condition     = contains(["standard", "high_performance"], var.tier)
    error_message = "tier must be \"standard\" or \"high_performance\"."
  }
}

variable "replication_type" {
  description = "Account replication: LRS or ZRS (the two a Premium block blob account offers). Check ZRS availability in your region."
  type        = string
  default     = "LRS"

  validation {
    condition     = contains(["LRS", "ZRS"], var.replication_type)
    error_message = "replication_type must be \"LRS\" or \"ZRS\"."
  }
}

variable "shared_access_key_enabled" {
  description = "Account keys on (the VM stacks authenticate with the connection string). False: Entra ID only; the caller's azurerm provider then needs storage_use_azuread = true."
  type        = bool
  default     = true
}
