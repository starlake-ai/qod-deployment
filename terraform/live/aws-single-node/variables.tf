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

variable "metrics_sink" {
  description = "Manager metrics sink: prometheus | aws | azure | gcp | none. Default prometheus exposes /metrics. Set 'aws' to push to CloudWatch; that also attaches an EC2 instance profile granting cloudwatch:PutMetricData."
  type        = string
  default     = "prometheus"
  validation {
    condition     = contains(["prometheus", "aws", "azure", "gcp", "none"], var.metrics_sink)
    error_message = "metrics_sink must be one of: prometheus, aws, azure, gcp, none."
  }
}

variable "metrics_aws_namespace" {
  description = "CloudWatch namespace when metrics_sink=aws. Ignored otherwise."
  type        = string
  default     = "quack-on-demand"
}

variable "metrics_aws_step_sec" {
  description = "CloudWatch publish interval (seconds) when metrics_sink=aws. Ignored otherwise."
  type        = number
  default     = 60
}

variable "operator_cidr" {
  description = "CIDR allowed to reach SSH (22). Set to your.ip/32."
  type        = string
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
  description = "Manager admin (UI/API) password. Leave empty to auto-generate a random one."
  type        = string
  default     = "admin"
  sensitive   = true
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

variable "qod_version" {
  description = "quack-on-demand release to download from Maven Central"
  type        = string
  default     = "0.3.2-SNAPSHOT"
}

variable "qod_repo_url" {
  description = "Git URL of the app repo (provides scripts/ on the VM)"
  type        = string
  default     = "https://github.com/starlake-ai/quack-on-demand.git"
}

variable "nuke_on_first_boot" {
  description = "Wipe state on the FIRST boot only (run-jar.sh NUKE=1). A marker file prevents re-firing on systemd restarts; a re-apply that replaces the instance re-triggers it."
  type        = bool
  default     = false
}

variable "load_tpch_scale" {
  description = "If > 0, seed the demo and load TPC-H into acme/acme_tpch at this scale factor on FIRST boot only (run-jar.sh LOAD_TPCH). 0 skips TPC-H. Large scales need a bigger instance_type and more NVMe."
  type        = number
  default     = 0
}

variable "load_tpcds_scale" {
  description = "If > 0, seed the demo and load TPC-DS into globex/globex_tpcds at this scale factor on FIRST boot only (run-jar.sh LOAD_TPCDS). 0 skips TPC-DS. Independent of load_tpch_scale."
  type        = number
  default     = 0
}

variable "ducklake_storage" {
  description = "Where DuckLake parquet data lives: \"nvme\" (local instance-store/root-disk scratch — fast but EPHEMERAL, lost on stop/terminate/replace; suited to load-and-destroy stress tests) or \"s3\" (durable, network-backed)."
  type        = string
  default     = "nvme"
  validation {
    condition     = contains(["nvme", "s3"], var.ducklake_storage)
    error_message = "ducklake_storage must be \"nvme\" or \"s3\"."
  }
}
