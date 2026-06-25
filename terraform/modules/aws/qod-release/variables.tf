variable "namespace" {
  type    = string
  default = "quack-on-demand"
}

variable "release_name" {
  type    = string
  default = "quack-on-demand"
}

variable "chart_path" {
  description = "Local path to the quack-on-demand Helm chart"
  type        = string
}

variable "manager_image_repository" {
  type    = string
  default = "starlakeai/quack-on-demand"
}

variable "manager_image_tag" {
  description = "Pinned manager image tag"
  type        = string
}

variable "node_image" {
  description = "Pinned Quack node image (repository:tag)"
  type        = string
}

variable "pg_host" {
  type = string
}

variable "pg_port" {
  type    = number
  default = 5432
}

variable "pg_user" {
  type = string
}

variable "pg_password" {
  type      = string
  sensitive = true
}

variable "pg_dbname" {
  type    = string
  default = "qod"
}

variable "s3_bucket" {
  type = string
}

variable "s3_region" {
  type = string
}

variable "s3_access_key_id" {
  type      = string
  sensitive = true
}

variable "s3_secret_access_key" {
  type      = string
  sensitive = true
}

variable "admin_username" {
  type    = string
  default = "admin@localhost.local,admin"
}

variable "admin_password" {
  type      = string
  sensitive = true
}

variable "api_key" {
  type      = string
  sensitive = true
}

variable "nlb_annotations" {
  description = "Annotations applied to both LoadBalancer Services (REST/UI + FlightSQL)"
  type        = map(string)
  default = {
    "service.beta.kubernetes.io/aws-load-balancer-type"                              = "nlb"
    "service.beta.kubernetes.io/aws-load-balancer-scheme"                            = "internet-facing"
    "service.beta.kubernetes.io/aws-load-balancer-cross-zone-load-balancing-enabled" = "true"
  }
}

variable "node_default_cpu" {
  description = "LimitRange default CPU request injected into requestless Quack node pods"
  type        = string
  default     = "3"
}

variable "node_default_memory" {
  description = "LimitRange default memory request injected into requestless Quack node pods"
  type        = string
  default     = "32Gi"
}
