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
  description = "Prefix for all resource names and the EKS cluster name"
  type        = string
  default     = "qod"
}

variable "operator_cidr" {
  description = "CIDR allowed to reach the public EKS API endpoint (your kubectl/helm client). Set to your.ip/32."
  type        = string
}

variable "vpc_cidr" {
  description = "VPC CIDR block"
  type        = string
  default     = "10.42.0.0/16"
}

variable "cluster_version" {
  description = "EKS Kubernetes minor version"
  type        = string
  default     = "1.31"
}

variable "node_instance_types" {
  description = "Instance-store-NVMe node types. Default r6id.4xlarge (16 vCPU / 128 GB / ~950 GB NVMe)."
  type        = list(string)
  default     = ["r6id.4xlarge"]
}

variable "node_count" {
  description = "Fixed node count (no autoscaler). 4 x r6id.4xlarge holds ~12 node pods (>= the ~10 SF=100 target) at the 32Gi default request."
  type        = number
  default     = 4
}

variable "db_instance_class" {
  description = "RDS instance class (heavier than single-node for SF=100 + 10 clients)"
  type        = string
  default     = "db.r6g.large"
}

variable "db_username" {
  description = "RDS master username"
  type        = string
  default     = "qodadmin"
}

variable "db_skip_final_snapshot" {
  description = "Skip the RDS final snapshot on destroy (true = fast teardown, data lost)"
  type        = bool
  default     = true
}

variable "chart_path" {
  description = "Local path to the quack-on-demand Helm chart (defaults to the sibling app repo)"
  type        = string
  default     = ""
}

variable "manager_image_tag" {
  description = "Pinned quack-on-demand manager image tag"
  type        = string
  default     = "0.1.0"
}

variable "node_image" {
  description = "Pinned Quack node image (repository:tag). No 0.1.0 node release exists yet; override for a reproducible tag."
  type        = string
  default     = "starlakeai/quack-on-demand-node:latest-snapshot"
}

variable "admin_username" {
  description = "Manager admin username(s) seeded on boot. Comma-separated for multiple."
  type        = string
  default     = "admin@localhost.local,admin"
}

variable "admin_password" {
  description = "Manager admin (UI/API) password. Empty auto-generates a random one."
  type        = string
  default     = ""
}

variable "metrics_sink" {
  description = "Manager metrics sink: prometheus | aws | azure | gcp | none. Default prometheus exposes /metrics. Set 'aws' to push to CloudWatch; that also provisions an IRSA role granting the manager cloudwatch:PutMetricData."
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

variable "flightsql_tls_existing_secret" {
  description = "Opt-in: name of a pre-created Kubernetes Secret (in the release namespace) holding a CA-signed FlightSQL cert + key. Empty (default) keeps the self-signed cert. Requires chart support that mounts flightsql.tls.existingSecret (not yet wired), so this is inert until that lands."
  type        = string
  default     = ""
}

variable "flightsql_tls_cert_key" {
  description = "Key within flightsql_tls_existing_secret holding the PEM cert chain. Ignored when the secret name is empty."
  type        = string
  default     = "server-cert.pem"
}

variable "flightsql_tls_key_key" {
  description = "Key within flightsql_tls_existing_secret holding the PEM private key. Ignored when the secret name is empty."
  type        = string
  default     = "server-key.pem"
}

variable "node_default_cpu" {
  description = "LimitRange default CPU request for requestless Quack node pods"
  type        = string
  default     = "3"
}

variable "node_default_memory" {
  description = "LimitRange default memory request for requestless Quack node pods"
  type        = string
  default     = "32Gi"
}
