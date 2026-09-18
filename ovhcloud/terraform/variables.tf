# --- Provider/project coordinates ------------------------------------------

variable "service_name" {
  description = "OVHcloud Public Cloud project ID (the 32-char hex id, not the display name)"
  type        = string
}

variable "region" {
  description = "Public Cloud region for compute, network and database (e.g. GRA11, SBG5). Must be a region of an EU sovereign location."
  type        = string
  default     = "GRA11"
}

variable "s3_region" {
  description = "Object Storage region in lower case (e.g. gra, sbg). Keep it in the same location as var.region for latency and zero inter-DC egress."
  type        = string
  default     = "gra"
}

variable "name_prefix" {
  description = "Prefix for all resource names"
  type        = string
  default     = "qod"
}

# --- Network ----------------------------------------------------------------

variable "private_network_cidr" {
  description = "CIDR of the private subnet carrying VM <-> PostgreSQL traffic"
  type        = string
  default     = "10.42.0.0/24"
}

# --- Firewall (SR-4) --------------------------------------------------------

variable "flightsql_allowed_cidrs" {
  description = "CIDRs allowed to reach the FlightSQL port (31338). EMPTY by default: nobody can connect until you add your own ranges."
  type        = list(string)
  default     = []
}

variable "operator_cidr" {
  description = "Single CIDR allowed to reach SSH (22) and, when rest_ui_public is true, the REST/UI port (20900). Set to your.ip/32."
  type        = string
}

variable "rest_ui_public" {
  description = "Open the REST/UI port (20900) to operator_cidr. false (default) keeps the management surface reachable only through an SSH tunnel (SR-3)."
  type        = bool
  default     = false
}

# --- Compute (FR-5) ---------------------------------------------------------

variable "instance_flavor" {
  description = "Public Cloud flavor name. Default b3-16 (8 vCPU / 16 GB) has NO local NVMe: scratch falls back to the root disk, fine for evaluation. For production analytics pick an i1-* IOPS flavor (local NVMe); without local NVMe, DuckDB spill and cache I/O run at ceph-volume speed and large queries slow down dramatically."
  type        = string
  default     = "b3-16"
}

variable "image_name" {
  description = "Glance image name for the instance OS"
  type        = string
  default     = "Ubuntu 24.04"
}

variable "ssh_public_key" {
  description = "SSH public key material for the instance login user"
  type        = string
}

# --- Managed PostgreSQL (FR-1..4) -------------------------------------------

variable "db_plan" {
  description = "Managed PostgreSQL plan. essential = 1 node, no HA (matches the spec's no-HA posture)."
  type        = string
  default     = "essential"
}

variable "db_flavor" {
  description = "Managed PostgreSQL node flavor"
  type        = string
  default     = "db1-4"
}

variable "db_version" {
  description = "PostgreSQL major version"
  type        = string
  default     = "16"
}

variable "db_port_override" {
  description = "Managed PostgreSQL port. 0 (default) derives the real per-cluster port from the cluster's endpoint attributes; set only if OVH's API ever fails to expose it."
  type        = number
  default     = 0
}

variable "db_deletion_protection" {
  description = "Refuse to destroy the database cluster (and the catalog in it) unless first disabled. Keep true outside throwaway tests."
  type        = bool
  default     = true
}

# --- QoD install (FR-11) ----------------------------------------------------

variable "qod_version" {
  description = "quack-on-demand release tag to install (exact version, e.g. \"0.9.2\"). Unpinned installs are refused."
  type        = string
  default     = "0.9.2"

  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+$", var.qod_version))
    error_message = "qod_version must be an exact release version like \"0.9.2\". \"latest\", \"BUILD\" and \"LOCAL\" are not allowed here (FR-11: no unpinned installs)."
  }
}

variable "qod_repo_url" {
  description = "Git URL of the app repo (provides scripts/ on the VM; cloned at tag v<qod_version>)"
  type        = string
  default     = "https://github.com/starlake-ai/quack-on-demand.git"
}

# --- QoD configuration (FR-16, FR-17, SR-1, SR-2) ---------------------------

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
    condition     = length(var.admin_password) >= 12 && lower(var.admin_password) != "admin"
    error_message = "admin_password must be at least 12 characters and must not be a default-like value (SR-1)."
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
