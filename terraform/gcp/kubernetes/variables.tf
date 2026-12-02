# --- Project and location -------------------------------------------------------

variable "project" {
  description = "Google Cloud project id."
  type        = string
}

variable "region" {
  description = "Region of the VPC, Cloud SQL and the bucket."
  type        = string
  default     = "europe-west1"
}

variable "zone" {
  description = "Zone of the cluster and its node pools, and of the Anywhere Cache with high_performance. Empty: \"<region>-b\". It must offer query_machine_type, and Anywhere Cache for high_performance."
  type        = string
  default     = ""
}

variable "name_prefix" {
  description = "Prefix of every resource name: cluster, VPC, Cloud SQL instance, bucket, service accounts."
  type        = string
  default     = "qod-gke"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{4,19}[a-z0-9]$", var.name_prefix))
    error_message = "name_prefix must be 6 to 21 lowercase letters, digits and dashes, start with a letter and end with a letter or digit: the bucket's service account id appends \"-ducklake\" within GCP's 30 characters."
  }
}

variable "labels" {
  description = "Labels on every Google resource that takes labels (provider default_labels)."
  type        = map(string)
  default     = {}
}

variable "deletion_protection" {
  description = "Refuse to destroy the GKE cluster and the Cloud SQL instance (which holds every catalog). To tear down: set false, terraform apply, then terraform destroy."
  type        = bool
  default     = true
}

# --- Network ----------------------------------------------------------------------

variable "subnet_cidr" {
  description = "Subnet of the nodes. GKE also puts the control plane's private endpoint in it."
  type        = string
  default     = "10.10.0.0/20"

  validation {
    condition     = can(cidrhost(var.subnet_cidr, 0))
    error_message = "subnet_cidr must be a CIDR such as 10.10.0.0/20."
  }
}

variable "pods_cidr" {
  description = "Secondary range of the Pods (a /24 per node)."
  type        = string
  default     = "10.20.0.0/14"

  validation {
    condition     = can(cidrhost(var.pods_cidr, 0))
    error_message = "pods_cidr must be a CIDR such as 10.20.0.0/14."
  }
}

variable "services_cidr" {
  description = "Secondary range of the Services. Its first address is the kubernetes Service's ClusterIP."
  type        = string
  default     = "10.24.0.0/20"

  validation {
    condition     = can(cidrhost(var.services_cidr, 0))
    error_message = "services_cidr must be a CIDR such as 10.24.0.0/20."
  }
}

# --- Cluster ----------------------------------------------------------------------

variable "operator_cidr" {
  description = "Your range, for example 203.0.113.4/32. With api_authorized_cidrs, the only range that reaches the Kubernetes API; also the admin UI's with rest_ui_public. Terraform talks to the API itself, so the machine running it must be in one of these ranges."
  type        = string

  validation {
    condition     = can(cidrhost(var.operator_cidr, 0))
    error_message = "operator_cidr must be a CIDR such as 203.0.113.4/32."
  }
}

variable "api_authorized_cidrs" {
  description = "More ranges allowed to reach the Kubernetes API, for example a CI runner's."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for c in var.api_authorized_cidrs : can(cidrhost(c, 0))])
    error_message = "Every api_authorized_cidrs entry must be a CIDR such as 198.51.100.0/24."
  }
}

variable "release_channel" {
  description = "GKE release channel: RAPID, REGULAR or STABLE."
  type        = string
  default     = "REGULAR"

  validation {
    condition     = contains(["RAPID", "REGULAR", "STABLE"], var.release_channel)
    error_message = "release_channel must be RAPID, REGULAR or STABLE."
  }
}

variable "system_machine_type" {
  description = "Machine type of the system pool: the managers, the collector and GKE's own pods."
  type        = string
  default     = "e2-standard-4"
}

variable "system_node_count" {
  description = "Nodes in the system pool. 2 keeps a manager running when a node goes."
  type        = number
  default     = 2

  validation {
    condition     = var.system_node_count >= 1 && floor(var.system_node_count) == var.system_node_count
    error_message = "system_node_count must be a whole number of at least 1."
  }
}

variable "query_machine_type" {
  description = "Machine type of the query pool. Default c3-standard-4-lssd: 4 vCPU, 16 GB, one 375 GiB local SSD, the smallest C3 with local SSD. More memory: c4-highmem-8-lssd (62 GB, 1 SSD), c3d-highmem-8-lssd (64 GB, 1 SSD), or n2-highmem-16 with query_local_ssd_count = 2."
  type        = string
  default     = "c3-standard-4-lssd"
}

variable "query_local_ssd_count" {
  description = "Local SSDs backing the query nodes' ephemeral storage (container layers and emptyDir volumes, where query pods spill). On a -lssd machine type, the count it carries: 1 for c3-standard-4-lssd, c4-highmem-8-lssd and c3d-highmem-8-lssd, 2 for c3-standard-8-lssd. N2 and N2D: 1 to 24."
  type        = number
  default     = 1

  validation {
    condition     = var.query_local_ssd_count >= 1 && var.query_local_ssd_count <= 24 && floor(var.query_local_ssd_count) == var.query_local_ssd_count
    error_message = "query_local_ssd_count must be a whole number from 1 to 24: the query pool exists to spill on local SSD."
  }
}

variable "query_node_count" {
  description = "Nodes in the query pool."
  type        = number
  default     = 1

  validation {
    condition     = var.query_node_count >= 1 && floor(var.query_node_count) == var.query_node_count
    error_message = "query_node_count must be a whole number of at least 1."
  }
}

variable "query_boot_disk_type" {
  description = "Boot disk type of the query nodes. Empty: hyperdisk-balanced on the C4, N4 and H4 families (they boot only from Hyperdisk), pd-balanced otherwise."
  type        = string
  default     = ""
}

# --- Catalog ----------------------------------------------------------------------

variable "db_tier" {
  description = "Cloud SQL machine tier (Enterprise edition). Default db-custom-2-7680 (2 vCPU, 7.5 GB) with db_max_connections = 400: query pods hold their own catalog connections."
  type        = string
  default     = "db-custom-2-7680"
}

variable "db_max_connections" {
  description = "Cloud SQL max_connections flag. null keeps the tier's memory-based default."
  type        = number
  default     = 400

  validation {
    condition     = var.db_max_connections == null || try(var.db_max_connections >= 100, false)
    error_message = "db_max_connections must be at least 100 (or null for the tier default)."
  }
}

variable "db_disk_size_gb" {
  description = "Cloud SQL initial storage in GB (autoresize on)."
  type        = number
  default     = 20
}

# --- Object storage ---------------------------------------------------------------

variable "bucket_name" {
  description = "Exact bucket name. Empty: <name_prefix>-ducklake-<8 hex>. Bucket names are global across all of GCS."
  type        = string
  default     = ""
}

variable "object_storage_tier" {
  description = "\"standard\" (the bucket), or \"high_performance\": an Anywhere Cache in the query zone in front of it. See the README before choosing it: creation can wait up to 48 hours for capacity, and destroy waits 65 minutes."
  type        = string
  default     = "standard"

  validation {
    condition     = contains(["standard", "high_performance"], var.object_storage_tier)
    error_message = "object_storage_tier must be \"standard\" or \"high_performance\"."
  }
}

variable "anywhere_cache_ttl" {
  description = "How long a cached chunk stays after its last read, in seconds with an s suffix: 86400s (1 day) to 604800s (7 days)."
  type        = string
  default     = "86400s"

  validation {
    condition     = can(regex("^[0-9]+s$", var.anywhere_cache_ttl)) && try(tonumber(trimsuffix(var.anywhere_cache_ttl, "s")) >= 86400 && tonumber(trimsuffix(var.anywhere_cache_ttl, "s")) <= 604800, false)
    error_message = "anywhere_cache_ttl must be between 86400s and 604800s."
  }
}

variable "anywhere_cache_create_timeout" {
  description = "How long terraform apply waits for the Anywhere Cache to be created. Google can take up to 48 hours to find capacity in a zone; see the README."
  type        = string
  default     = "240m"
}

# --- QoD --------------------------------------------------------------------------

variable "namespace" {
  description = "Namespace of QoD."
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
  description = "Admin password, at least 12 characters. Empty: generated (see admin_password_command)."
  type        = string
  default     = ""
  sensitive   = true
}

variable "query_default_cpu" {
  description = "CPU request given to query pods."
  type        = string
  default     = "2"
}

variable "query_default_memory" {
  description = "Memory request given to query pods."
  type        = string
  default     = "8Gi"
}

# --- Exposure and TLS -------------------------------------------------------------

variable "flightsql_allowed_cidrs" {
  description = "Who reaches Flight SQL (31338) and Quack (9494). Empty: nobody outside the cluster."
  type        = list(string)
  default     = []
}

variable "rest_ui_public" {
  description = "Expose 20900 to operator_cidr. False: kubectl port-forward."
  type        = bool
  default     = false
}

variable "tls_mode" {
  description = "\"self-signed\" (generated, pin it in DuckDB) or \"provided\"."
  type        = string
  default     = "self-signed"
}

variable "tls_cert_pem" {
  description = "PEM certificate chain for tls_mode = provided."
  type        = string
  default     = ""
  sensitive   = true
}

variable "tls_key_pem" {
  description = "PEM private key (PKCS#8) for tls_mode = provided."
  type        = string
  default     = ""
  sensitive   = true
}

# --- Telemetry --------------------------------------------------------------------

variable "telemetry_destination" {
  description = "\"google_cloud\" (Cloud Monitoring and Cloud Logging), \"in_cluster\" (Prometheus, Loki, Grafana in the cluster), \"otlp\", \"remote_write\" or \"none\"."
  type        = string
  default     = "google_cloud"

  validation {
    condition     = contains(["google_cloud", "in_cluster", "otlp", "remote_write", "none"], var.telemetry_destination)
    error_message = "telemetry_destination must be google_cloud, in_cluster, otlp, remote_write or none."
  }
}

variable "telemetry_otlp" {
  description = "OTLP/HTTP endpoint for telemetry_destination = otlp."
  type        = object({ endpoint = string })
  default     = null
}

variable "telemetry_otlp_headers" {
  description = "OTLP headers (authentication)."
  type        = map(string)
  default     = {}
  sensitive   = true
}

variable "telemetry_remote_write" {
  description = "remote_write URL and optional Loki base URL for telemetry_destination = remote_write."
  type = object({
    url           = string
    username      = optional(string, "")
    loki_url      = optional(string, "")
    loki_username = optional(string, "")
  })
  default = null
}

variable "telemetry_remote_write_password" {
  description = "Basic auth password for remote_write."
  type        = string
  default     = ""
  sensitive   = true
}

variable "telemetry_loki_password" {
  description = "Basic auth password for Loki."
  type        = string
  default     = ""
  sensitive   = true
}

variable "metrics_retention" {
  description = "Prometheus retention (in_cluster)."
  type        = string
  default     = "15d"
}

variable "logs_retention" {
  description = "Loki retention (in_cluster)."
  type        = string
  default     = "7d"
}
