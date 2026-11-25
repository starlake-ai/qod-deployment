# --- Project and naming ---------------------------------------------------------

variable "project" {
  description = "GCP project id"
  type        = string
}

variable "region" {
  description = "Region of the Cloud Run service, Cloud SQL and the bucket (e.g. europe-west1)"
  type        = string
  default     = "europe-west1"
}

variable "name_prefix" {
  description = "Prefix of every resource name; also the Cloud Run service name. Lowercase letters, digits and dashes."
  type        = string
  default     = "qod"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{2,20}$", var.name_prefix))
    error_message = "name_prefix must be 3-21 characters: a lowercase letter, then lowercase letters, digits or dashes."
  }
}

variable "subnet_cidr" {
  description = "Subnet the service's Direct VPC egress draws its addresses from (Google recommends /26 or larger); also the source of its Cloud SQL connections"
  type        = string
  default     = "10.42.0.0/24"
}

# --- Exposure ---------------------------------------------------------------------

variable "ingress" {
  description = "Who reaches the service URL. \"all\" (default): the internet, over HTTPS; QoD's own login is the gate. \"internal\": this project's VPC networks (and Shared VPC / VPC-SC peers) only. \"internal-and-cloud-load-balancing\": internal plus an external Application Load Balancer you put in front (for Cloud Armor IP allow-lists)."
  type        = string
  default     = "all"

  validation {
    condition     = contains(["all", "internal", "internal-and-cloud-load-balancing"], var.ingress)
    error_message = "ingress must be \"all\", \"internal\" or \"internal-and-cloud-load-balancing\"."
  }
}

# --- QoD --------------------------------------------------------------------------

variable "qod_image" {
  description = "Image repository of the QoD manager (Docker Hub); the tag is qod_version"
  type        = string
  default     = "docker.io/starlakeai/quack-on-demand"
}

variable "qod_version" {
  description = "Tag of qod_image: an exact release. Changing it rolls out a new revision."
  type        = string
  default     = "0.14.2"

  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+$", var.qod_version))
    error_message = "qod_version must be an exact release like \"0.14.2\"."
  }
}

variable "haproxy_image" {
  description = "HAProxy image of the edge sidecar that splits the one Cloud Run port between FlightSQL, Quack and REST/UI. Pinned to an exact patch release."
  type        = string
  default     = "docker.io/library/haproxy:3.0.31"

  validation {
    condition     = can(regex(":[0-9]+\\.[0-9]+\\.[0-9]+$", var.haproxy_image))
    error_message = "haproxy_image must carry an exact version tag such as haproxy:3.0.31."
  }
}

variable "admin_username" {
  description = "Admin user name(s) seeded on the first boot, comma-separated; all share admin_password"
  type        = string
  default     = "admin@localhost.local,admin"
}

variable "admin_password" {
  description = "Admin (UI, REST, FlightSQL superuser) password. NO DEFAULT. The service is reachable from the internet with ingress = \"all\": pick a long one."
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.admin_password) >= 12 && !contains(["admin", "password", "changeme", "qod"], lower(var.admin_password)) && !can(regex("[\\r\\n]", var.admin_password))
    error_message = "admin_password must be at least 12 characters, must not be a default-like value, and must not contain a newline."
  }
}

variable "duckdb_memory_fraction" {
  description = "Share of the QoD container's memory given to DuckDB (memory_limit). The rest is the JVM, the in-memory container filesystem and headroom."
  type        = number
  default     = 0.5

  validation {
    condition     = var.duckdb_memory_fraction > 0 && var.duckdb_memory_fraction <= 0.8
    error_message = "duckdb_memory_fraction must be in (0, 0.8]."
  }
}

variable "maintenance_enabled" {
  description = "Run QoD's DuckLake maintenance scheduler (compaction, snapshot expiry)"
  type        = bool
  default     = true
}

variable "maintenance_min_interval_min" {
  description = "Minimum minutes between two maintenance runs of one database"
  type        = number
  default     = 30
}

# --- Cloud Run sizing ---------------------------------------------------------------

variable "cpu" {
  description = "vCPUs of the QoD container. The HAProxy sidecar adds 1, and an instance holds at most 8 in total."
  type        = number
  default     = 4

  validation {
    condition     = contains([1, 2, 4, 6], var.cpu)
    error_message = "cpu must be 1, 2, 4 or 6 (Cloud Run allows 8 vCPUs per instance, and the sidecar takes 1)."
  }
}

variable "memory_gib" {
  description = "Memory of the QoD container, in GiB. Cloud Run's container filesystem is in memory, so anything QoD writes outside the scratch disk counts here."
  type        = number
  default     = 16

  validation {
    condition     = var.memory_gib >= 2 && var.memory_gib <= 31 && floor(var.memory_gib) == var.memory_gib
    error_message = "memory_gib must be a whole number from 2 to 31 (32 GiB per instance, minus the sidecar)."
  }
}

variable "scratch_disk_gb" {
  description = "Ephemeral disk for DuckDB spill (temp_directory), in GiB. Wiped whenever the instance stops; never holds data. Cloud Run gives 10 GiB per instance by default: more needs a quota increase."
  type        = number
  default     = 10

  validation {
    condition     = var.scratch_disk_gb >= 1 && var.scratch_disk_gb <= 100 && floor(var.scratch_disk_gb) == var.scratch_disk_gb
    error_message = "scratch_disk_gb must be a whole number from 1 to 100."
  }
}

variable "request_timeout_sec" {
  description = "Longest a single request (a query, a Quack call, a FlightSQL stream) may run before Cloud Run cuts it. Max 3600."
  type        = number
  default     = 3600

  validation {
    condition     = var.request_timeout_sec >= 60 && var.request_timeout_sec <= 3600
    error_message = "request_timeout_sec must be between 60 and 3600."
  }
}

variable "service_deletion_protection" {
  description = "Refuse to destroy the Cloud Run service until this is set to false and applied. The service holds no data, so false is the default."
  type        = bool
  default     = false
}

# --- Cloud SQL --------------------------------------------------------------------

variable "db_tier" {
  description = "Cloud SQL machine tier (Enterprise edition)"
  type        = string
  default     = "db-custom-1-3840"
}

variable "db_disk_size_gb" {
  description = "Cloud SQL disk size in GB (auto-grows). The catalog grows with file and row-group count, not raw data size."
  type        = number
  default     = 20
}

variable "db_deletion_protection" {
  description = "Refuse to destroy the Cloud SQL instance (and the catalog in it) unless first disabled. Keep true outside throwaway tests."
  type        = bool
  default     = true
}

variable "bucket_name" {
  description = "Name of the GCS bucket holding the DuckLake data. Empty (default) generates <name_prefix>-ducklake-<8 hex>. Bucket names are global across all of GCS, and changing it on an existing stack replaces the bucket (refused while it holds data)."
  type        = string
  default     = ""

  validation {
    condition     = var.bucket_name == "" || (can(regex("^[a-z0-9][a-z0-9._-]{1,61}[a-z0-9]$", var.bucket_name)) && !startswith(var.bucket_name, "goog") && !can(regex("\\.\\.", var.bucket_name)))
    error_message = "bucket_name must be empty (generated) or a valid GCS name: 3-63 characters of lowercase letters, digits, dashes, underscores and dots, starting and ending with a letter or digit, not starting with \"goog\"."
  }
}
