variable "name" {
  type = string
}

variable "access_logging" {
  description = "Enable S3 server access logging on the DuckLake bucket into a dedicated logs bucket (benchmark ground truth)."
  type        = bool
  default     = false
}
