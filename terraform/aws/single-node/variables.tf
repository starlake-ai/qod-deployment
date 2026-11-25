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
  description = "Prefix for all resource names"
  type        = string
  default     = "qod"
}

variable "operator_cidr" {
  description = "CIDR allowed to reach SSH (22) and, when rest_ui_public is true, the REST/UI port (20900) in network_mode = \"public\". Set to your.ip/32."
  type        = string
}

variable "flightsql_allowed_cidrs" {
  description = "CIDRs allowed to reach the FlightSQL port (31338) in network_mode = \"public\". EMPTY by default: nobody can connect until you add your own ranges."
  type        = list(string)
  default     = []
}

variable "rest_ui_public" {
  description = "Open the REST/UI port (20900) to operator_cidr in network_mode = \"public\". false (default) keeps the management surface reachable only through an SSH tunnel."
  type        = bool
  default     = false
}

variable "vpc_cidr" {
  description = "VPC CIDR block"
  type        = string
  default     = "10.42.0.0/16"
}

variable "instance_type" {
  description = "EC2 instance type for the manager"
  type        = string
  default     = "t3.large"
}

variable "ssh_public_key" {
  description = "SSH public key material for the instance login user"
  type        = string
}

variable "db_instance_class" {
  description = "RDS instance class"
  type        = string
  default     = "db.t3.medium"
}

variable "db_username" {
  description = "RDS master username"
  type        = string
  default     = "qodadmin"
}

variable "admin_username" {
  description = "Manager admin username(s) seeded on boot. Comma-separated for multiple; all get the admin role + admin_password."
  type        = string
  default     = "admin@localhost.local,admin"
}

variable "admin_password" {
  description = "Manager admin (UI/API) password. NO DEFAULT; the host refuses to boot QoD with a default-like value."
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.admin_password) >= 12 && !contains(["admin", "password", "changeme", "qod"], lower(var.admin_password)) && !can(regex("[\\r\\n]", var.admin_password))
    error_message = "admin_password must be at least 12 characters, must not be a default-like value, and must not contain a newline (it would corrupt /etc/quack-on-demand.env)."
  }
}

variable "db_allocated_storage" {
  description = "RDS storage in GiB for the DuckLake catalog (grows with file/row-group count, not raw data size)"
  type        = number
  default     = 20
}

variable "db_skip_final_snapshot" {
  description = "Skip the RDS final snapshot on destroy. true = fast teardown, catalog LOST; false = retain a snapshot."
  type        = bool
  default     = true
}

variable "qod_image" {
  description = "Docker image repository of the QoD manager; the tag is qod_version"
  type        = string
  default     = "starlakeai/quack-on-demand"
}

variable "qod_version" {
  description = "Tag of qod_image to run: an exact release (e.g. \"0.14.2\") or \"latest\" (the newest release, resolved once at first pull). Changing it replaces the instance."
  type        = string
  default     = "0.14.2"

  validation {
    condition     = var.qod_version == "latest" || can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+$", var.qod_version))
    error_message = "qod_version must be an exact release like \"0.6.1\" or \"latest\" (BUILD/LOCAL were run-jar.sh modes and no longer apply)."
  }
}

variable "local_postgres_image" {
  description = "PostgreSQL image used when postgres_mode = \"local\". Pinned to an exact minor (QoD needs PostgreSQL 16+)."
  type        = string
  default     = "postgres:16.16"
}

variable "nuke_on_first_boot" {
  description = "Wipe state on the FIRST boot only (drops the qod, acme_tpch and globex_tpcds databases and, with local storage, the local DuckLake data). A marker file prevents re-firing on systemd restarts. Without a data volume, a re-apply that replaces the instance re-triggers it; with one, the marker lives on the volume and an instance replacement does not."
  type        = bool
  default     = false
}

variable "load_tpch_scale" {
  description = "If > 0, seed the demo and load TPC-H into acme/acme_tpch at this scale factor on FIRST boot only (the image's load-tpch-dbgen.sh in a one-shot container). 0 skips TPC-H. Large scales need a bigger instance_type and more NVMe."
  type        = number
  default     = 0
}

variable "demo_profile" {
  description = "Which bundled bootstrap manifest a LOAD_* first boot imports (QOD_BOOTSTRAP_YAML=classpath:bootstrap-demo[-minimal].yaml). \"full\" = tenants acme (pools bi + etl) + globex, 2 nodes per pool. \"minimal\" = tenant acme only, one pool bi with a single dual node - use for benchmark boxes so all RAM belongs to the measured pool. \"minimal\" skips any TPC-DS load (no globex tenant)."
  type        = string
  default     = "full"
  validation {
    condition     = contains(["full", "minimal"], var.demo_profile)
    error_message = "demo_profile must be \"full\" or \"minimal\"."
  }
}

variable "load_tpcds_scale" {
  description = "If > 0, seed the demo and load TPC-DS into globex/globex_tpcds at this scale factor on FIRST boot only (the image's load-tpcds-dbgen.sh in a one-shot container). 0 skips TPC-DS. Independent of load_tpch_scale."
  type        = number
  default     = 0
}

# --- Setup options ------------------------------------------------------------

variable "ducklake_storage" {
  description = "Where DuckLake parquet data lives: \"s3\" (default: a dedicated bucket with a scoped IAM user) or \"local\" (a persistent EBS volume mounted at /srv/qod-data; survives instance replacement, destroyed by terraform destroy). Instance-store NVMe, when present, is only ever scratch/spill."
  type        = string
  default     = "s3"
  validation {
    condition     = contains(["s3", "local"], var.ducklake_storage)
    error_message = "ducklake_storage must be \"s3\" or \"local\" (\"nvme\" was replaced by \"local\", a persistent EBS volume)."
  }
}

variable "postgres_mode" {
  description = "Where the control plane and DuckLake catalogs live: \"managed\" (default: RDS PostgreSQL 16) or \"local\" (a PostgreSQL container on the instance, 127.0.0.1 only, data on the persistent EBS volume)."
  type        = string
  default     = "managed"
  validation {
    condition     = contains(["managed", "local"], var.postgres_mode)
    error_message = "postgres_mode must be \"managed\" or \"local\"."
  }
}

variable "network_mode" {
  description = "\"public\" (default): public subnet + Elastic IP; SSH from operator_cidr, FlightSQL from flightsql_allowed_cidrs, REST/UI from operator_cidr only when rest_ui_public. \"private\": private subnet, no public IP, egress through a NAT gateway (~USD 35/month + per-GB); SSH, REST/UI and FlightSQL open to the VPC CIDR plus private_access_cidrs only."
  type        = string
  default     = "public"
  validation {
    condition     = contains(["public", "private"], var.network_mode)
    error_message = "network_mode must be \"public\" or \"private\"."
  }
}

variable "private_access_cidrs" {
  description = "Extra source CIDRs (VPN, peered VPCs, Transit Gateway) allowed to reach SSH, REST/UI and FlightSQL in network_mode = \"private\". The VPC CIDR is always allowed."
  type        = list(string)
  default     = []
}

variable "data_volume_size_gb" {
  description = "Size of the persistent EBS data volume created when ducklake_storage = \"local\" or postgres_mode = \"local\""
  type        = number
  default     = 100
  validation {
    condition     = var.data_volume_size_gb >= 10
    error_message = "data_volume_size_gb must be at least 10."
  }
}

variable "data_volume_type" {
  description = "EBS type of the data volume"
  type        = string
  default     = "gp3"
}

variable "s3_access_logging" {
  description = "Enable S3 server access logging on the DuckLake bucket (used by the benchmark harness)."
  type        = bool
  default     = false
}
