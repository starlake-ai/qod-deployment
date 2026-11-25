variable "namespace" {
  description = "Kubernetes namespace to create and install the Helm release into"
  type        = string
  default     = "quack-on-demand"
}

variable "release_name" {
  description = "Helm release name for the quack-on-demand chart"
  type        = string
  default     = "quack-on-demand"
}

variable "chart_path" {
  description = "Local path to the quack-on-demand Helm chart"
  type        = string
}

variable "manager_image_repository" {
  description = "Container image repository for the quack-on-demand manager"
  type        = string
  default     = "starlakeai/quack-on-demand"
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
  description = "PostgreSQL host (RDS endpoint)"
  type        = string
}

variable "pg_port" {
  description = "PostgreSQL port"
  type        = number
  default     = 5432
}

variable "pg_user" {
  description = "PostgreSQL username"
  type        = string
}

variable "pg_password" {
  description = "PostgreSQL password"
  type        = string
  sensitive   = true
}

variable "pg_dbname" {
  description = "PostgreSQL database name used by the manager"
  type        = string
  default     = "qod"
}

variable "s3_bucket" {
  description = "S3 bucket name for DuckLake parquet data"
  type        = string
}

variable "s3_region" {
  description = "AWS region of the S3 bucket"
  type        = string
}

variable "s3_access_key_id" {
  description = "AWS access key ID for the scoped S3 IAM user"
  type        = string
  sensitive   = true
}

variable "s3_secret_access_key" {
  description = "AWS secret access key for the scoped S3 IAM user"
  type        = string
  sensitive   = true
}

variable "admin_username" {
  description = "Manager admin username(s) seeded on boot; comma-separated for multiple"
  type        = string
  default     = "admin@localhost.local,admin"
}

variable "admin_password" {
  description = "Manager admin password for the UI and API"
  type        = string
  sensitive   = true
}

variable "api_key" {
  description = "API key pre-seeded into the manager on first boot"
  type        = string
  sensitive   = true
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

variable "flightsql_tls_existing_secret" {
  description = "Name of a pre-created Kubernetes Secret holding a CA-signed FlightSQL cert + key. Empty (default) keeps the manager's auto-generated self-signed cert. NOTE: requires chart support that mounts flightsql.tls.existingSecret; the chart declares these values but does not yet wire the volume mount, so this is inert until that lands."
  type        = string
  default     = ""
}

variable "flightsql_tls_cert_key" {
  description = "Key within flightsql_tls_existing_secret holding the PEM cert chain (chart default: server-cert.pem). Ignored when flightsql_tls_existing_secret is empty."
  type        = string
  default     = "server-cert.pem"
}

variable "flightsql_tls_key_key" {
  description = "Key within flightsql_tls_existing_secret holding the PEM private key (chart default: server-key.pem). Ignored when flightsql_tls_existing_secret is empty."
  type        = string
  default     = "server-key.pem"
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

variable "routing_cache_aware" {
  description = "QOD_ROUTING_CACHE_AWARE: true = directory-lite cache-aware routing (0.6.0 default), false = least-loaded. The benchmark A/B toggle."
  type        = bool
  default     = true
}
