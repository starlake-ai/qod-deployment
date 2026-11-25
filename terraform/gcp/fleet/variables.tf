# --- Project coordinates ------------------------------------------------------

variable "project" {
  description = "GCP project id"
  type        = string
}

variable "region" {
  description = "Region for compute, Cloud SQL, the load balancer and the bucket (e.g. europe-west1)"
  type        = string
  default     = "europe-west1"
}

variable "zone" {
  description = "Zone of every fleet VM. Empty = \"<region>-b\"."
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

# --- Fleet topology -------------------------------------------------------------

variable "worker_count" {
  description = "Fleet VMs. Every VM runs a QoD fleet worker; the first manager_count of them also run a manager."
  type        = number
  default     = 3

  validation {
    condition     = var.worker_count >= 2 && var.worker_count <= 200 && floor(var.worker_count) == var.worker_count
    error_message = "worker_count must be a whole number between 2 and 200 (it must hold at least two managers)."
  }
}

variable "manager_count" {
  description = "Managers, at least 2 (QoD's active-active HA mode). They run on VMs 0 .. manager_count-1, next to those VMs' workers. Must not exceed worker_count."
  type        = number
  default     = 2

  validation {
    condition     = var.manager_count >= 2 && floor(var.manager_count) == var.manager_count
    error_message = "manager_count must be a whole number of at least 2."
  }
}

variable "network_mode" {
  description = "\"public\" (default): the client load balancer has a regional external IP. \"private\": internal load balancer, reached from the VPC, a VPN or peering. The VMs never have external IPs and always egress through Cloud NAT."
  type        = string
  default     = "public"

  validation {
    condition     = contains(["public", "private"], var.network_mode)
    error_message = "network_mode must be \"public\" or \"private\"."
  }
}

# --- Network ------------------------------------------------------------------

variable "subnet_cidr" {
  description = "CIDR of the fleet subnet. VM i gets host 10+i; the internal load balancer (private mode) gets host 5."
  type        = string
  default     = "10.42.0.0/24"
}

# --- Firewall (SR-4) ----------------------------------------------------------

variable "flightsql_allowed_cidrs" {
  description = "CIDRs allowed to reach FlightSQL (31338) and the DuckDB front door (9494) through the load balancer. EMPTY by default: nobody can connect until you add your own ranges."
  type        = list(string)
  default     = []
}

variable "operator_cidr" {
  description = "CIDR allowed to reach REST/UI (20900) through the load balancer when rest_ui_public is true. SSH always goes through IAP (35.235.240.0/20)."
  type        = string
}

variable "rest_ui_public" {
  description = "Forward REST/UI (20900) on the load balancer, open to operator_cidr. false (default) keeps the management surface reachable only through an SSH tunnel to a manager (SR-3)."
  type        = bool
  default     = false
}

# --- Compute (FR-5) -----------------------------------------------------------

variable "machine_type" {
  description = "Machine type of every fleet VM. Default e2-standard-4 (4 vCPU / 16 GB) has no local SSD: spill goes to the boot disk. For analytics pick an n2/n2d/c3 type with local_ssd_count > 0 (e2 types cannot carry local SSDs)."
  type        = string
  default     = "e2-standard-4"
}

variable "local_ssd_count" {
  description = "Local NVMe SSDs (375 GB each) per VM for DuckDB spill, RAID0 when several. 0 = spill on the boot disk."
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
  description = "Cloud SQL machine tier (Enterprise edition). Default db-custom-2-7680 (2 vCPU / 7.5 GB) with db_max_connections = 400: every fleet node holds its own catalog connections on top of each manager's pool."
  type        = string
  default     = "db-custom-2-7680"
}

variable "db_max_connections" {
  description = "Cloud SQL max_connections flag (at least 200 for a fleet; the default tier allows 400). null keeps the tier's memory-based default."
  type        = number
  default     = 400

  validation {
    condition     = var.db_max_connections == null || try(var.db_max_connections >= 200, false)
    error_message = "db_max_connections must be at least 200 (or null for the tier default)."
  }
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
  description = "Docker image repository of QoD (manager and worker roles); the tag is qod_version."
  type        = string
  default     = "starlakeai/quack-on-demand"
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

variable "haproxy_image" {
  description = "HAProxy image of the local heartbeat proxy on every VM. Pinned to an exact patch release."
  type        = string
  default     = "haproxy:3.0.31"

  validation {
    condition     = can(regex(":[0-9]+\\.[0-9]+\\.[0-9]+$", var.haproxy_image))
    error_message = "haproxy_image must carry an exact version tag such as haproxy:3.0.31 (no unpinned installs)."
  }
}

# --- QoD configuration (FR-16, FR-17, SR-1, SR-2) -----------------------------

variable "duckdb_memory_fraction" {
  description = "Fraction of a VM's RAM given to DuckDB as memory_limit on its fleet node, so large queries spill instead of triggering the OOM killer. Default 0.5: on manager VMs the node shares RAM with the manager JVM."
  type        = number
  default     = 0.5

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
  description = "Manager admin (UI/API) password, the same on every manager. NO DEFAULT (FR-6); a manager refuses to boot if this is \"admin\" (SR-1)."
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.admin_password) >= 12 && lower(var.admin_password) != "admin" && !can(regex("[\\r\\n]", var.admin_password))
    error_message = "admin_password must be at least 12 characters, must not be a default-like value (SR-1), and must not contain a newline (it would corrupt /etc/quack-on-demand.env)."
  }
}

variable "tls_mode" {
  description = "FlightSQL edge certificate source (SR-2): \"self-signed\" lets each manager generate its own cert at boot (clients must skip verification; evaluation posture), \"provided\" installs tls_cert_pem/tls_key_pem on every manager (production posture; the cert should name the load balancer address)."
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
