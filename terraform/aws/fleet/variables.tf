# --- Provider / naming -------------------------------------------------------

variable "region" {
  description = "AWS region"
  type        = string
  default     = "eu-west-3"
}

variable "aws_profile" {
  description = "AWS CLI profile name; empty uses the default credential chain"
  type        = string
  default     = ""
}

variable "name_prefix" {
  description = "Prefix for all resource names (keep it short: NLB and target group names are capped at 32 characters)"
  type        = string
  default     = "qod"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,15}$", var.name_prefix))
    error_message = "name_prefix must be 2 to 16 lowercase letters, digits or dashes, starting with a letter."
  }
}

# --- Topology ------------------------------------------------------------------

variable "worker_count" {
  description = "Number of fleet VMs. Every VM runs a QoD fleet worker (one Quack node); the first manager_count VMs also run a manager."
  type        = number
  default     = 3

  validation {
    condition     = var.worker_count >= 2 && floor(var.worker_count) == var.worker_count
    error_message = "worker_count must be a whole number of at least 2 (it must hold manager_count managers, and manager_count is at least 2)."
  }
}

variable "manager_count" {
  description = "Number of QoD managers (active-active, leader elected through PostgreSQL). At least 2, at most worker_count: managers run on worker VMs."
  type        = number
  default     = 2

  validation {
    condition     = var.manager_count >= 2 && floor(var.manager_count) == var.manager_count
    error_message = "manager_count must be a whole number of at least 2 (HA: one manager can fail)."
  }
}

variable "instance_type" {
  description = "EC2 type of every fleet VM (managers share theirs with a node)"
  type        = string
  default     = "m6i.xlarge"
}

variable "ssh_public_key" {
  description = "SSH public key for the ubuntu user on every VM"
  type        = string
}

# --- Network -------------------------------------------------------------------

variable "network_mode" {
  description = "\"public\" (default): internet-facing NLB. \"private\": internal NLB with a private address in the VPC. The VMs never have public IPs; they egress through the NAT gateway either way."
  type        = string
  default     = "public"

  validation {
    condition     = contains(["public", "private"], var.network_mode)
    error_message = "network_mode must be \"public\" or \"private\"."
  }
}

variable "vpc_cidr" {
  description = "VPC CIDR block (VMs live in the two private /24s carved from it)"
  type        = string
  default     = "10.42.0.0/16"
}

variable "operator_cidr" {
  description = "CIDR allowed to SSH (NLB port 22, which reaches manager 0) and, when rest_ui_public, the REST/UI. Set to your.ip/32."
  type        = string
}

variable "flightsql_allowed_cidrs" {
  description = "CIDRs allowed to reach FlightSQL (31338) and DuckDB quack: (9494) through the NLB. EMPTY by default: nobody can connect until you add your own ranges."
  type        = list(string)
  default     = []
}

variable "rest_ui_public" {
  description = "Add a 20900 (REST/UI) listener to the NLB, open to operator_cidr. false (default) keeps the management surface behind an SSH tunnel."
  type        = bool
  default     = false
}

# --- RDS -----------------------------------------------------------------------

variable "db_instance_class" {
  description = "RDS instance class. db.t3.medium (4 GiB) gives max_connections of about 400; the managers and every node hold catalog connections."
  type        = string
  default     = "db.t3.medium"
}

variable "db_username" {
  description = "RDS master username"
  type        = string
  default     = "qodadmin"
}

variable "db_allocated_storage" {
  description = "RDS storage in GiB for the DuckLake catalog"
  type        = number
  default     = 20
}

variable "db_skip_final_snapshot" {
  description = "Skip the RDS final snapshot on destroy. true = fast teardown, catalog LOST; false = retain a snapshot."
  type        = bool
  default     = true
}

# --- QoD -----------------------------------------------------------------------

variable "qod_image" {
  description = "Docker image of QoD (manager and worker roles); the tag is qod_version"
  type        = string
  default     = "starlakeai/quack-on-demand"
}

variable "qod_version" {
  description = "QoD release to run on every VM: the tag of qod_image (exact version, e.g. \"0.14.2\"). Unpinned tags are refused."
  type        = string
  default     = "0.14.2"

  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+$", var.qod_version))
    error_message = "qod_version must be an exact release version like \"0.14.2\" (no \"latest\")."
  }
}

variable "haproxy_image" {
  description = "HAProxy image of the local heartbeat proxy on every VM. Pinned to an exact version."
  type        = string
  default     = "haproxy:3.0.31"

  validation {
    condition     = can(regex(":[0-9]+\\.[0-9]+\\.[0-9]+$", var.haproxy_image))
    error_message = "haproxy_image must carry an exact version tag such as haproxy:3.0.31."
  }
}

variable "duckdb_memory_fraction" {
  description = "Fraction of VM RAM given to DuckDB as memory_limit on each node. 0.5 by default: on manager VMs the node shares RAM with the manager JVM."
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
  description = "Manager admin (UI/API) password. NO DEFAULT; the managers refuse to boot with a default-like value."
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.admin_password) >= 12 && lower(var.admin_password) != "admin" && !can(regex("[\\r\\n]", var.admin_password))
    error_message = "admin_password must be at least 12 characters, must not be a default-like value, and must not contain a newline (it would corrupt /etc/quack-on-demand.env)."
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

variable "ami_arch" {
  description = "Ubuntu image architecture: amd64, or arm64 for Graviton instance types"
  type        = string
  default     = "amd64"
}

variable "ecr_registry" {
  description = "Private ECR registry host the VMs log in to before a pull (empty: none)"
  type        = string
  default     = ""
}

variable "runner_count" {
  description = "Benchmark runner VMs (0 or 1)"
  type        = number
  default     = 0
}

variable "runner_instance_type" {
  description = "Instance type of the benchmark runner"
  type        = string
  default     = "m8g.2xlarge"
}
