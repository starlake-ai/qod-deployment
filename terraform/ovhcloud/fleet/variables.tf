# --- Provider/project coordinates ------------------------------------------

variable "service_name" {
  description = "OVHcloud Public Cloud project ID (the 32-char hex id, not the display name)"
  type        = string
}

variable "region" {
  description = "Public Cloud region for compute, network, load balancer and database (e.g. GRA11, SBG5)."
  type        = string
  default     = "GRA11"
}

variable "s3_region" {
  description = "Object Storage region in lower case (e.g. gra, sbg), in the same location as var.region."
  type        = string
  default     = "gra"
}

variable "name_prefix" {
  description = "Prefix for all resource names. Differs from the single-node default so both stacks can share a project."
  type        = string
  default     = "qodfleet"
}

# --- Fleet size ----------------------------------------------------------------

variable "worker_count" {
  description = "Number of fleet VMs. Every VM runs a QoD fleet worker (one query node); the first manager_count VMs also run a manager."
  type        = number
  default     = 3

  validation {
    condition     = var.worker_count >= 2 && var.worker_count <= 90 && floor(var.worker_count) == var.worker_count
    error_message = "worker_count must be a whole number from 2 to 90 (VMs take the fixed addresses .10 to .99 of the subnet)."
  }
}

variable "manager_count" {
  description = "Number of QoD managers (HA, active-active, leader elected through PostgreSQL), placed on the first manager_count VMs. At least 2, at most worker_count."
  type        = number
  default     = 2

  validation {
    condition     = var.manager_count >= 2 && floor(var.manager_count) == var.manager_count
    error_message = "manager_count must be a whole number of at least 2."
  }
}

# --- Network -------------------------------------------------------------------

variable "network_mode" {
  description = "\"public\" (default): the load balancer gets a floating IP from Ext-Net. \"private\": the load balancer keeps only its private address. The VMs never have a public IP either way; they egress through the Public Cloud Gateway."
  type        = string
  default     = "public"

  validation {
    condition     = contains(["public", "private"], var.network_mode)
    error_message = "network_mode must be \"public\" or \"private\"."
  }
}

variable "private_network_cidr" {
  description = "CIDR of the private subnet. /24 or larger: .5 is the load balancer, .10 to .99 the VMs, DHCP hands out .100 and up."
  type        = string
  default     = "10.43.0.0/24"

  validation {
    condition     = can(cidrhost(var.private_network_cidr, 0)) && tonumber(split("/", var.private_network_cidr)[1]) <= 24
    error_message = "private_network_cidr must be a valid IPv4 CIDR of /24 or larger."
  }
}

variable "vlan_id" {
  description = "vRack VLAN of the private network. Differs from the single-node default (142) so both stacks can share a project."
  type        = number
  default     = 143
}

variable "gateway_model" {
  description = "OVH Public Cloud Gateway size (s, m or l): the fleet's only egress."
  type        = string
  default     = "s"

  validation {
    condition     = contains(["s", "m", "l"], var.gateway_model)
    error_message = "gateway_model must be \"s\", \"m\" or \"l\"."
  }
}

variable "lb_flavor" {
  description = "OVH Public Cloud Load Balancer flavor (small, medium, large, xl)."
  type        = string
  default     = "small"
}

# --- Access (SR-3, SR-4) -------------------------------------------------------

variable "flightsql_allowed_cidrs" {
  description = "Client ranges allowed on the load balancer's FlightSQL (31338) and DuckDB (9494) listeners. EMPTY by default: no client listener exists until you add your ranges."
  type        = list(string)
  default     = []
}

variable "operator_cidr" {
  description = "Range allowed on the load balancer's SSH listener (22, to manager 0) and, when rest_ui_public is true, its REST/UI listener (20900). In private mode, a range that reaches the private network."
  type        = string
}

variable "rest_ui_public" {
  description = "Add a REST/UI (20900) listener on the load balancer, limited to operator_cidr. false (default) keeps it reachable only through an SSH tunnel (SR-3)."
  type        = bool
  default     = false
}

# --- Compute -------------------------------------------------------------------

variable "instance_flavor" {
  description = "Flavor of every fleet VM. Default b3-16 (4 vCPU / 16 GB, no local NVMe: spill on the root disk). i1-* flavors add local NVMe for spill."
  type        = string
  default     = "b3-16"
}

variable "image_name" {
  description = "Glance image name for the VM OS"
  type        = string
  default     = "Ubuntu 24.04"
}

variable "ssh_public_key" {
  description = "SSH public key material for the VM login user (ubuntu)"
  type        = string
}

# --- Managed PostgreSQL --------------------------------------------------------

variable "db_plan" {
  description = "Managed PostgreSQL plan. essential = 1 node, no HA."
  type        = string
  default     = "essential"
}

variable "db_flavor" {
  description = "Managed PostgreSQL node flavor. Default db1-15 (15 GB): OVH allows about 100 connections per 4 GB, so roughly 375, enough for the managers' pools plus every fleet node's catalog connections. db1-4 (about 100) is too small for a fleet."
  type        = string
  default     = "db1-15"
}

variable "db_version" {
  description = "PostgreSQL major version"
  type        = string
  default     = "16"
}

variable "db_port_override" {
  description = "Managed PostgreSQL port. 0 (default) derives it from the cluster's endpoint attributes."
  type        = number
  default     = 0
}

variable "db_deletion_protection" {
  description = "Refuse to destroy the database cluster (and the catalog in it) unless first disabled."
  type        = bool
  default     = true
}

# --- Images (FR-11) ------------------------------------------------------------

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
    error_message = "qod_version must be an exact release version like \"0.14.2\" (no unpinned installs)."
  }
}

variable "haproxy_image" {
  description = "HAProxy image of the per-VM heartbeat proxy (workers to managers). Pinned to an exact release."
  type        = string
  default     = "haproxy:3.0.31"

  validation {
    condition     = can(regex(":[0-9]+\\.[0-9]+\\.[0-9]+$", var.haproxy_image))
    error_message = "haproxy_image must carry an exact version tag such as haproxy:3.0.31 (no unpinned installs)."
  }
}

# --- QoD configuration (FR-16, FR-17, SR-1, SR-2) ---------------------------

variable "duckdb_memory_fraction" {
  description = "Fraction of VM RAM given to each fleet node as DuckDB memory_limit. Default 0.5: manager VMs share their RAM with a node and the manager JVM."
  type        = number
  default     = 0.5

  validation {
    condition     = var.duckdb_memory_fraction > 0 && var.duckdb_memory_fraction < 0.9
    error_message = "duckdb_memory_fraction must be in (0, 0.9)."
  }
}

variable "maintenance_enabled" {
  description = "Enable QoD's maintenance scheduler (compaction, snapshot expiry, orphan file cleanup)"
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
  description = "Manager admin (UI/API) password. NO DEFAULT; the managers refuse to boot if this is \"admin\" (SR-1)."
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
