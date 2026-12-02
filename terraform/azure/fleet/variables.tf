# --- Location -----------------------------------------------------------------

variable "location" {
  description = "Azure region for every resource (e.g. westeurope, francecentral, germanywestcentral)"
  type        = string
  default     = "westeurope"
}

variable "name_prefix" {
  description = "Prefix for all resource names (the resource group is <prefix>-rg)"
  type        = string
  default     = "qodfleet"
}

# --- Fleet topology -------------------------------------------------------------

variable "worker_count" {
  description = "Number of VMs. Every VM runs a QoD fleet worker (one quack node); the first manager_count of them also run a QoD manager. At most 200 (static addresses .10 to .209 of the VM subnet)."
  type        = number
  default     = 3

  validation {
    condition     = var.worker_count >= 2 && var.worker_count <= 200 && floor(var.worker_count) == var.worker_count
    error_message = "worker_count must be a whole number between 2 and 200."
  }
}

variable "manager_count" {
  description = "Number of QoD managers (active-active, leader elected through PostgreSQL). At least 2, at most worker_count: managers run on worker VMs 0 .. manager_count-1."
  type        = number
  default     = 2

  validation {
    condition     = var.manager_count >= 2 && floor(var.manager_count) == var.manager_count
    error_message = "manager_count must be a whole number of at least 2 (a fleet needs a standby manager)."
  }
}

variable "network_mode" {
  description = "\"public\" (default): the client load balancer gets a static public IP. \"private\": the load balancer has a private frontend in the VM subnet, reached from the VNet, a VPN or peering. The VMs never have public IPs; they always egress through a NAT gateway. In private mode operator_cidr and flightsql_allowed_cidrs must be ranges that reach the VNet."
  type        = string
  default     = "public"

  validation {
    condition     = contains(["public", "private"], var.network_mode)
    error_message = "network_mode must be \"public\" or \"private\"."
  }
}

# --- Network ----------------------------------------------------------------

variable "vnet_cidr" {
  description = "VNet address space. The VM subnet is its /24 number 1 (VMs at .10 upwards, a private load balancer frontend at .6), the PostgreSQL subnet its /24 number 2."
  type        = string
  default     = "10.42.0.0/16"
}

# --- Firewall (SR-4) --------------------------------------------------------

variable "flightsql_allowed_cidrs" {
  description = "CIDRs allowed to reach FlightSQL (31338) and the DuckDB quack: port (9494) through the load balancer. EMPTY by default: nobody can connect until you add your own ranges."
  type        = list(string)
  default     = []
}

variable "operator_cidr" {
  description = "Single CIDR allowed to reach SSH (load balancer port 22, forwarded to manager 0) and, when rest_ui_public is true, REST/UI (20900). Set to your.ip/32."
  type        = string
}

variable "rest_ui_public" {
  description = "Balance REST/UI (20900) on the load balancer, open to operator_cidr. false (default) keeps the management surface reachable only through an SSH tunnel (SR-3)."
  type        = bool
  default     = false
}

# --- Compute ----------------------------------------------------------------

variable "vm_size" {
  description = "VM size of every fleet VM. Default Standard_D4s_v5 (4 vCPU / 16 GB) has no local temp or NVMe disk: spill falls back to the OS disk. For analytics pick a size with local NVMe (Standard_L*s_v3) or a temp disk (Standard_D*ds_v5)."
  type        = string
  default     = "Standard_D4s_v5"
}

variable "ssh_public_key" {
  description = "SSH public key material for the ubuntu login user on every VM"
  type        = string
}

# --- Managed PostgreSQL ------------------------------------------------------

variable "db_sku" {
  description = "Flexible Server SKU. Default B_Standard_B2s (2 vCores, 4 GB) allows 429 connections, 414 of them for users (Azure reserves 15), enough for the managers' pools plus every fleet node's catalog connections; move to a General Purpose SKU (GP_Standard_D2ds_v5) for sustained load."
  type        = string
  default     = "B_Standard_B2s"
}

variable "db_storage_mb" {
  description = "Flexible Server storage in MB"
  type        = number
  default     = 32768
}

variable "db_version" {
  description = "PostgreSQL major version"
  type        = string
  default     = "16"
}

# --- Images (FR-11) ---------------------------------------------------------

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
  description = "HAProxy image of the per-VM heartbeat proxy (workers reach a live manager through it). Pinned to an exact version."
  type        = string
  default     = "haproxy:3.0.31"

  validation {
    condition     = can(regex(":[0-9]+\\.[0-9]+\\.[0-9]+$", var.haproxy_image))
    error_message = "haproxy_image must carry an exact version tag such as haproxy:3.0.31 (no unpinned installs)."
  }
}

# --- QoD configuration (FR-16, FR-17, SR-1, SR-2) ---------------------------

variable "duckdb_memory_fraction" {
  description = "Fraction of each VM's RAM given to its quack node as DuckDB memory_limit, so large queries spill instead of triggering the OOM killer. Lower than single-node because manager VMs share their RAM with a manager JVM."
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
  description = "Manager admin (UI/API) password, the same on every manager. NO DEFAULT (FR-6); the managers refuse to boot if this is \"admin\" (SR-1)."
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.admin_password) >= 12 && lower(var.admin_password) != "admin" && !can(regex("[\\r\\n]", var.admin_password))
    error_message = "admin_password must be at least 12 characters, must not be a default-like value (SR-1), and must not contain a newline (it would corrupt /etc/quack-on-demand.env)."
  }
}

variable "tls_mode" {
  description = "Manager certificate (FlightSQL and quack:): \"self-signed\" (default: one certificate Terraform generates for every manager; clients skip verification or pin its fingerprint) or \"provided\" (tls_cert_pem/tls_key_pem installed on every manager; it should name the load balancer address)."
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
