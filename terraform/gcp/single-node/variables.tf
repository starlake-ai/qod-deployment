# --- Project coordinates ------------------------------------------------------

variable "project" {
  description = "GCP project id"
  type        = string
}

variable "region" {
  description = "Region for compute, Cloud SQL and the bucket (e.g. europe-west1)"
  type        = string
  default     = "europe-west1"
}

variable "zone" {
  description = "Zone for the VM and its data disk. Empty = \"<region>-b\"."
  type        = string
  default     = ""
}

variable "name_prefix" {
  description = "Prefix for all resource names. Lower case letters, digits and dashes; it also prefixes the bucket service account id, which allows 30 characters."
  type        = string
  default     = "qod"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{2,20}$", var.name_prefix))
    error_message = "name_prefix must be 3-21 characters of [a-z0-9-] starting with a letter."
  }
}

# --- Setup options ------------------------------------------------------------

variable "ducklake_storage" {
  description = "Where DuckLake parquet data lives: \"s3\" (default: the cloud's object storage, here a GCS bucket reached through its S3-compatible API with a bucket-scoped HMAC key) or \"local\" (a persistent disk attached to the VM, mounted at /srv/qod-data; no bucket is created)."
  type        = string
  default     = "s3"

  validation {
    condition     = contains(["s3", "local"], var.ducklake_storage)
    error_message = "ducklake_storage must be \"s3\" or \"local\"."
  }
}

variable "postgres_mode" {
  description = "Where the control plane and DuckLake catalogs live: \"managed\" (default: Cloud SQL for PostgreSQL 16, private IP only) or \"local\" (a PostgreSQL container on the VM, listening on 127.0.0.1 only, data on the persistent disk)."
  type        = string
  default     = "managed"

  validation {
    condition     = contains(["managed", "local"], var.postgres_mode)
    error_message = "postgres_mode must be \"managed\" or \"local\"."
  }
}

variable "network_mode" {
  description = "\"public\" (default): the VM gets a static external IP. \"private\": internal IP only, egress through Cloud NAT, reached through IAP, a VPN or peering. In private mode operator_cidr and flightsql_allowed_cidrs must be ranges that reach the VPC (35.235.240.0/20 is IAP TCP forwarding)."
  type        = string
  default     = "public"

  validation {
    condition     = contains(["public", "private"], var.network_mode)
    error_message = "network_mode must be \"public\" or \"private\"."
  }
}

variable "data_volume_size_gb" {
  description = "Size of the persistent disk created when ducklake_storage = \"local\" or postgres_mode = \"local\". It holds the local DuckLake data and/or the local PostgreSQL data, and survives instance replacement (it is destroyed by terraform destroy)."
  type        = number
  default     = 100

  validation {
    condition     = var.data_volume_size_gb >= 10
    error_message = "data_volume_size_gb must be at least 10."
  }
}

variable "data_volume_type" {
  description = "Persistent disk type for the data disk (pd-balanced, pd-ssd, ...)"
  type        = string
  default     = "pd-balanced"
}

# --- Network ------------------------------------------------------------------

variable "subnet_cidr" {
  description = "CIDR of the VM subnet"
  type        = string
  default     = "10.42.0.0/24"
}

# --- Firewall (SR-4) ----------------------------------------------------------

variable "flightsql_allowed_cidrs" {
  description = "CIDRs allowed to reach the FlightSQL port (31338). EMPTY by default: nobody can connect until you add your own ranges."
  type        = list(string)
  default     = []
}

variable "operator_cidr" {
  description = "Single CIDR allowed to reach SSH (22) and, when rest_ui_public is true, the REST/UI port (20900). Set to your.ip/32, or 35.235.240.0/20 to SSH through IAP in private mode."
  type        = string
}

variable "rest_ui_public" {
  description = "Open the REST/UI port (20900) to operator_cidr. false (default) keeps the management surface reachable only through an SSH tunnel (SR-3)."
  type        = bool
  default     = false
}

# --- Compute (FR-5) -----------------------------------------------------------

variable "machine_type" {
  description = "VM machine type. Default e2-standard-4 (4 vCPU / 16 GB) has no local SSD: spill goes to the boot disk, fine for evaluation. For analytics pick an n2/n2d/c3 type with local_ssd_count > 0 (e2 types cannot carry local SSDs)."
  type        = string
  default     = "e2-standard-4"
}

variable "local_ssd_count" {
  description = "Local NVMe SSDs (375 GB each) for DuckDB spill, RAID0 when several. 0 = spill on the boot disk."
  type        = number
  default     = 0
}

variable "image" {
  description = "Boot image (project/family)"
  type        = string
  default     = "ubuntu-os-cloud/ubuntu-2404-lts-amd64"
}

variable "ssh_public_key" {
  description = "SSH public key material for the ubuntu login user"
  type        = string
}

# --- Cloud SQL (FR-1..4) ------------------------------------------------------

variable "db_tier" {
  description = "Cloud SQL machine tier (Enterprise edition)"
  type        = string
  default     = "db-custom-1-3840"
}

variable "db_disk_size_gb" {
  description = "Cloud SQL initial storage in GB (autoresize on)"
  type        = number
  default     = 10
}

variable "db_deletion_protection" {
  description = "Refuse to destroy the Cloud SQL instance (and the catalog in it) unless first disabled. Keep true outside throwaway tests."
  type        = bool
  default     = true
}

# --- QoD install (FR-11) ------------------------------------------------------

variable "qod_image" {
  description = "Docker image repository of the QoD manager; the tag is qod_version."
  type        = string
  default     = "starlakeai/quack-on-demand"
}

variable "local_postgres_image" {
  description = "PostgreSQL image used when postgres_mode = \"local\". Pinned to an exact minor (QoD needs PostgreSQL 16+)."
  type        = string
  default     = "postgres:16.16"

  validation {
    condition     = can(regex(":[0-9]+\\.[0-9]+", var.local_postgres_image))
    error_message = "local_postgres_image must carry an exact version tag such as postgres:16.16 (no unpinned installs)."
  }
}

variable "qod_version" {
  description = "quack-on-demand release to run: the tag of qod_image (exact version, e.g. \"0.14.2\"). Unpinned tags are refused."
  type        = string
  default     = "0.14.2"

  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+$", var.qod_version))
    error_message = "qod_version must be an exact release version like \"0.14.2\". \"latest\", \"BUILD\" and \"LOCAL\" are not allowed here (FR-11: no unpinned installs)."
  }
}

# --- QoD configuration (FR-16, FR-17, SR-1, SR-2) -----------------------------

variable "duckdb_memory_fraction" {
  description = "Fraction of host RAM given to DuckDB as memory_limit on the spawned node, so large queries spill to scratch instead of triggering the OOM killer. The JVM manager gets most of the rest."
  type        = number
  default     = 0.6

  validation {
    condition     = var.duckdb_memory_fraction > 0 && var.duckdb_memory_fraction < 0.9
    error_message = "duckdb_memory_fraction must be in (0, 0.9): the JVM manager and OS need the remainder."
  }
}

variable "maintenance_enabled" {
  description = "Enable QoD's maintenance scheduler (compaction, snapshot expiry, orphan file cleanup) (FR-17)"
  type        = bool
  default     = true
}

variable "maintenance_min_interval_min" {
  description = "Minimum minutes between two maintenance runs of the same database"
  type        = number
  default     = 30
}

variable "admin_username" {
  description = "Manager admin username(s) seeded on boot. Comma-separated for multiple; all get the admin role + admin_password."
  type        = string
  default     = "admin@localhost.local,admin"
}

variable "admin_password" {
  description = "Manager admin (UI/API) password. NO DEFAULT (FR-6); the host refuses to boot QoD if this is \"admin\" (SR-1)."
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.admin_password) >= 12 && lower(var.admin_password) != "admin" && !can(regex("[\\r\\n]", var.admin_password))
    error_message = "admin_password must be at least 12 characters, must not be a default-like value (SR-1), and must not contain a newline (it would corrupt /etc/quack-on-demand.env)."
  }
}

variable "tls_mode" {
  description = "FlightSQL edge certificate source (SR-2): \"self-signed\" lets QoD auto-generate a cert at boot (clients must skip verification; evaluation posture), \"provided\" installs tls_cert_pem/tls_key_pem (production posture)."
  type        = string
  default     = "self-signed"

  validation {
    condition     = contains(["self-signed", "provided"], var.tls_mode)
    error_message = "tls_mode must be \"self-signed\" or \"provided\"."
  }
}

variable "tls_cert_pem" {
  description = "PEM certificate chain for the FlightSQL edge. Required when tls_mode = \"provided\"."
  type        = string
  default     = ""
  sensitive   = true
}

variable "tls_key_pem" {
  description = "PEM private key for the FlightSQL edge. Required when tls_mode = \"provided\"."
  type        = string
  default     = ""
  sensitive   = true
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
