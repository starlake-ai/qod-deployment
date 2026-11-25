variable "name" {
  description = "Name prefix"
  type        = string
}

variable "region" {
  description = "GCP region"
  type        = string
}

variable "tier" {
  description = "Cloud SQL machine tier"
  type        = string
}

variable "disk_size_gb" {
  description = "Initial storage in GB (autoresize on)"
  type        = number
}

variable "deletion_protection" {
  description = "Refuse to destroy the instance (and the catalog in it) unless first disabled"
  type        = bool
}

variable "private_network" {
  description = "VPC id Cloud SQL gets its private IP in (after Private Service Access exists)"
  type        = string
}

variable "max_connections" {
  description = "Cloud SQL max_connections flag; null keeps the tier's default"
  type        = number
  default     = null
}
