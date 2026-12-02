# --- Provider / naming -------------------------------------------------------

variable "region" {
  description = "AWS region."
  type        = string
  default     = "eu-west-3"
}

variable "aws_profile" {
  description = "AWS CLI profile. Empty: the default credential chain. Also passed to `aws eks get-token`, which the kubernetes and helm providers run."
  type        = string
  default     = ""
}

variable "name_prefix" {
  description = "Prefix of every resource name, and the EKS cluster name."
  type        = string
  default     = "qod"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,15}$", var.name_prefix))
    error_message = "name_prefix must be 2 to 16 lowercase letters, digits or dashes, starting with a letter."
  }
}

variable "extra_tags" {
  description = "Tags added to every AWS resource (default_tags), for example { purpose = \"qod-smoke\" }."
  type        = map(string)
  default     = {}
}

# --- Network -------------------------------------------------------------------

variable "vpc_cidr" {
  description = "VPC CIDR. The network module carves two public and two private /24s from it; pods take their addresses from the private ones (Amazon VPC CNI)."
  type        = string
  default     = "10.42.0.0/16"

  validation {
    condition     = can(cidrhost(var.vpc_cidr, 0)) && !strcontains(var.vpc_cidr, ":")
    error_message = "vpc_cidr must be an IPv4 CIDR such as 10.42.0.0/16."
  }
}

variable "service_cidr" {
  description = "Kubernetes Service CIDR (service_ipv4_cidr). The kubernetes Service ClusterIP is its first host, which the managers' API egress rule names. Must not overlap vpc_cidr."
  type        = string
  default     = "172.20.0.0/16"

  validation {
    condition = can(cidrhost(var.service_cidr, 0)) && !strcontains(var.service_cidr, ":") && (
      tonumber(split("/", var.service_cidr)[1]) >= 12 && tonumber(split("/", var.service_cidr)[1]) <= 24
    )
    error_message = "service_cidr must be an IPv4 CIDR between /12 and /24, such as 172.20.0.0/16."
  }
}

variable "operator_cidr" {
  description = "Your range, for example 203.0.113.4/32. The only public range that reaches the EKS API endpoint, and 20900 when rest_ui_public is true."
  type        = string

  validation {
    condition     = can(cidrhost(var.operator_cidr, 0))
    error_message = "operator_cidr must be a CIDR such as 203.0.113.4/32."
  }
}

# --- Cluster ---------------------------------------------------------------------

variable "kubernetes_version" {
  description = "EKS Kubernetes version."
  type        = string
  default     = "1.35"

  validation {
    condition     = can(regex("^1\\.[0-9]+$", var.kubernetes_version))
    error_message = "kubernetes_version must look like 1.35."
  }
}

variable "cluster_admin_arns" {
  description = "IAM principals (users or roles) given cluster admin through an EKS access entry, besides the identity running Terraform."
  type        = list(string)
  default     = []
}

variable "system_instance_type" {
  description = "EC2 type of the system node group (managers, CoreDNS, the EBS CSI controller, Prometheus and Loki with in_cluster)."
  type        = string
  default     = "m6i.xlarge"
}

variable "system_node_count" {
  description = "Nodes in the system group. 2 or more so the two managers can sit on different nodes."
  type        = number
  default     = 2

  validation {
    condition     = var.system_node_count >= 1 && floor(var.system_node_count) == var.system_node_count
    error_message = "system_node_count must be a whole number of at least 1."
  }
}

variable "query_instance_type" {
  description = "EC2 type of the query node group. It must have instance-store NVMe (a \"d\" type: r5d, m5d, c5d, i4i...): nodeadm builds a RAID0 from those disks and puts the kubelet, container and pod log directories on it, so query pod spill (an emptyDir) lands on NVMe. m6id and r6id are not offered in eu-west-3."
  type        = string
  default     = "r5d.2xlarge"
}

variable "query_node_count" {
  description = "Nodes in the query group (fixed size: no cluster autoscaler)."
  type        = number
  default     = 2

  validation {
    condition     = var.query_node_count >= 1 && floor(var.query_node_count) == var.query_node_count
    error_message = "query_node_count must be a whole number of at least 1."
  }
}

variable "node_root_volume_gb" {
  description = "EBS root volume of every node, in GiB. Query nodes keep their kubelet and container data on the NVMe RAID, not here."
  type        = number
  default     = 50
}

# --- PostgreSQL (RDS) --------------------------------------------------------

variable "db_instance_class" {
  description = "RDS instance class. db.t3.medium (4 GiB) gives max_connections of about 400; the managers and every query pod hold catalog connections."
  type        = string
  default     = "db.t3.medium"
}

variable "db_username" {
  description = "RDS master user, which QoD uses. It has CREATEDB (QoD creates one database per tenant) through rds_superuser, which is not a true PostgreSQL superuser."
  type        = string
  default     = "qodadmin"
}

variable "db_allocated_storage" {
  description = "RDS storage in GiB for the control plane and the DuckLake catalogs."
  type        = number
  default     = 20
}

variable "db_skip_final_snapshot" {
  description = "Skip the RDS final snapshot on destroy. true = fast teardown, catalogs LOST; false = keep a snapshot."
  type        = bool
  default     = true
}

# --- Object storage --------------------------------------------------------------

variable "object_storage_tier" {
  description = "\"standard\": an S3 general purpose bucket. \"high_performance\": an S3 Express One Zone directory bucket in the AZ of the private subnet express_subnet_index, with the query node group pinned to that subnet."
  type        = string
  default     = "standard"

  validation {
    condition     = contains(["standard", "high_performance"], var.object_storage_tier)
    error_message = "object_storage_tier must be \"standard\" or \"high_performance\"."
  }
}

variable "express_subnet_index" {
  description = "high_performance only: which private subnet (0 or 1) holds the directory bucket's AZ and the query nodes. Change it if S3 Express One Zone is not offered in that AZ."
  type        = number
  default     = 0

  validation {
    condition     = contains([0, 1], var.express_subnet_index)
    error_message = "express_subnet_index must be 0 or 1 (the network module creates two private subnets)."
  }
}

variable "bucket_force_destroy" {
  description = "Let destroy delete the bucket with the DuckLake files in it. false (default) keeps a non-empty bucket and fails the destroy."
  type        = bool
  default     = false
}

# --- QoD -------------------------------------------------------------------------

variable "namespace" {
  description = "Namespace of the QoD managers and query pods."
  type        = string
  default     = "qod"
}

variable "qod_version" {
  description = "QoD release (chart and images)."
  type        = string
  default     = "0.16.1"
}

variable "manager_replicas" {
  description = "QoD managers; 2 or more is HA."
  type        = number
  default     = 2
}

variable "admin_password" {
  description = "Admin password. Empty: generated; read it with admin_password_command."
  type        = string
  default     = ""
  sensitive   = true
}

variable "query_default_cpu" {
  description = "CPU request given to query pods that declare none."
  type        = string
  default     = "2"
}

variable "query_default_memory" {
  description = "Memory request given to query pods that declare none."
  type        = string
  default     = "8Gi"
}

# --- Exposure ---------------------------------------------------------------------

variable "flightsql_allowed_cidrs" {
  description = "Who reaches Flight SQL (31338) and Quack (9494) through the NLB. Empty: no load balancer, nobody outside the cluster."
  type        = list(string)
  default     = []
}

variable "rest_ui_public" {
  description = "Expose 20900 to operator_cidr through a second NLB. False: kubectl port-forward."
  type        = bool
  default     = false
}

variable "lb_annotations" {
  description = "Annotations of the client and admin Services. The default asks the in-tree AWS cloud provider for an NLB with instance targets, which keeps the client IP that the NetworkPolicy filters on; its default Classic LB hides it."
  type        = map(string)
  default     = { "service.beta.kubernetes.io/aws-load-balancer-type" = "nlb" }
}

# --- TLS ------------------------------------------------------------------------

variable "tls_mode" {
  description = "\"self-signed\" (one certificate for every manager, pinned by DuckDB) or \"provided\"."
  type        = string
  default     = "self-signed"
}

variable "tls_cert_pem" {
  description = "PEM certificate chain, tls_mode = \"provided\" only."
  type        = string
  default     = ""
  sensitive   = true
}

variable "tls_key_pem" {
  description = "PEM private key (PKCS#8), tls_mode = \"provided\" only."
  type        = string
  default     = ""
  sensitive   = true
}

# --- Telemetry --------------------------------------------------------------------

variable "telemetry_destination" {
  description = "\"cloudwatch\" (CloudWatch metrics through EMF and CloudWatch Logs, signed with the collector's Pod Identity), \"in_cluster\" (Prometheus, Loki, Grafana here), \"otlp\", \"remote_write\" or \"none\"."
  type        = string
  default     = "cloudwatch"

  validation {
    condition     = contains(["cloudwatch", "in_cluster", "otlp", "remote_write", "none"], var.telemetry_destination)
    error_message = "telemetry_destination must be cloudwatch, in_cluster, otlp, remote_write or none."
  }
}

variable "cloudwatch_metrics_namespace" {
  description = "CloudWatch metrics namespace of the QoD metrics, cloudwatch only."
  type        = string
  default     = "QoD"
}

variable "cloudwatch_retention_days" {
  description = "Retention of the CloudWatch log groups this stack creates, cloudwatch only."
  type        = number
  default     = 30

  validation {
    condition     = contains([1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288, 3653], var.cloudwatch_retention_days)
    error_message = "cloudwatch_retention_days must be a value CloudWatch Logs accepts, such as 7, 30 or 90."
  }
}

variable "telemetry_otlp" {
  description = "OTLP/HTTP endpoint for telemetry_destination = otlp."
  type        = object({ endpoint = string })
  default     = null
}

variable "telemetry_otlp_headers" {
  description = "Headers sent to the OTLP endpoint; stored in a Secret."
  type        = map(string)
  default     = {}
  sensitive   = true
}

variable "telemetry_remote_write" {
  description = "Prometheus remote_write URL (and optional Loki URL) for telemetry_destination = remote_write."
  type = object({
    url           = string
    username      = optional(string, "")
    loki_url      = optional(string, "")
    loki_username = optional(string, "")
  })
  default = null
}

variable "telemetry_remote_write_password" {
  description = "Basic auth password of telemetry_remote_write.username."
  type        = string
  default     = ""
  sensitive   = true
}

variable "telemetry_loki_password" {
  description = "Basic auth password of telemetry_remote_write.loki_username."
  type        = string
  default     = ""
  sensitive   = true
}
