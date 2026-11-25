variable "service_name" {
  description = "OVHcloud Public Cloud project ID"
  type        = string
}

variable "s3_region" {
  description = "Object Storage region, lower case (e.g. gra)"
  type        = string

  validation {
    condition     = lower(var.s3_region) == var.s3_region
    error_message = "s3_region must be lower case (OVH S3 region names are lower case, e.g. \"gra\")."
  }
}

variable "name" {
  description = "Name prefix"
  type        = string
}
