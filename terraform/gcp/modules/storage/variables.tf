variable "name" {
  description = "Name prefix (6-24 chars of [a-z0-9-] keep the service account id valid)"
  type        = string
}

variable "region" {
  description = "Bucket location (the stack region, so data and compute share it)"
  type        = string
}

variable "bucket_name" {
  description = "Exact bucket name; empty generates <name>-ducklake-<8 hex>. Bucket names are global across all of GCS."
  type        = string
  default     = ""

  validation {
    condition     = var.bucket_name == "" || (can(regex("^[a-z0-9][a-z0-9._-]{1,61}[a-z0-9]$", var.bucket_name)) && !startswith(var.bucket_name, "goog") && !can(regex("\\.\\.", var.bucket_name)))
    error_message = "bucket_name must be empty (generated) or a valid GCS name: 3-63 characters of lowercase letters, digits, dashes, underscores and dots, starting and ending with a letter or digit, not starting with \"goog\"."
  }
}
