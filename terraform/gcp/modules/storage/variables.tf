variable "name" {
  description = "Name prefix (6-24 chars of [a-z0-9-] keep the service account id valid)"
  type        = string
}

variable "region" {
  description = "Bucket location (the stack region, so data and compute share it)"
  type        = string
}
