# --- Azure --------------------------------------------------------------------

variable "location" {
  description = "Azure region of every resource. The default, francecentral, is where AKS was validated live for QoD; any region with AKS, Flexible Server and Azure Monitor workspaces works."
  type        = string
  default     = "francecentral"
}

variable "name_prefix" {
  description = "Prefix of every resource name; the resource group is <prefix>-rg. Lowercase letters and digits, 3 to 12 characters (it also prefixes the storage account and PostgreSQL server names)."
  type        = string
  default     = "qodaks"

  validation {
    condition     = can(regex("^[a-z][a-z0-9]{2,11}$", var.name_prefix))
    error_message = "name_prefix must be 3 to 12 lowercase letters and digits, starting with a letter."
  }
}

variable "vnet_cidr" {
  description = "VNet address space. The node subnet is its /24 number 1, the PostgreSQL subnet its /24 number 2. Must not overlap the pod (10.244.0.0/16) or service (10.0.0.0/16) ranges."
  type        = string
  default     = "10.42.0.0/16"

  validation {
    condition     = can(cidrsubnet(var.vnet_cidr, 8, 2))
    error_message = "vnet_cidr must be a CIDR of /16 to /22, such as 10.42.0.0/16."
  }
}

variable "operator_cidr" {
  description = "Your range, for example 203.0.113.4/32. The AKS API server accepts it (Terraform and kubectl run from it), and 20900 opens to it with rest_ui_public."
  type        = string

  validation {
    condition     = can(cidrhost(var.operator_cidr, 0))
    error_message = "operator_cidr must be a CIDR such as 203.0.113.4/32."
  }
}

variable "api_server_extra_cidrs" {
  description = "More ranges the AKS API server accepts, besides operator_cidr: a CI runner's egress IP, a bastion. Pods reach the API through the cluster's outbound IP, which AKS allows by itself."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for c in var.api_server_extra_cidrs : can(cidrhost(c, 0))])
    error_message = "Every api_server_extra_cidrs entry must be a CIDR such as 198.51.100.7/32."
  }
}

# --- Cluster ------------------------------------------------------------------

variable "kubernetes_version" {
  description = "AKS Kubernetes version (for example 1.36). Null: the region's default."
  type        = string
  default     = null
}

variable "aks_sku_tier" {
  description = "\"Free\" (no API server SLA) or \"Standard\" (uptime SLA, for production)."
  type        = string
  default     = "Free"

  validation {
    condition     = contains(["Free", "Standard"], var.aks_sku_tier)
    error_message = "aks_sku_tier must be \"Free\" or \"Standard\"."
  }
}

variable "system_vm_size" {
  description = "VM size of the system pool (AKS add-ons, the QoD managers, the collector)."
  type        = string
  default     = "Standard_E2ds_v4"
}

variable "system_node_count" {
  description = "System pool nodes. 2 or more, so the two managers run on different nodes."
  type        = number
  default     = 2

  validation {
    condition     = var.system_node_count >= 2 && floor(var.system_node_count) == var.system_node_count
    error_message = "system_node_count must be a whole number of at least 2."
  }
}

variable "query_vm_size" {
  description = "VM size of the query pool (QoD query pods). Production: a size with local NVMe, such as Standard_E8ds_v6, or an L-series (Standard_L8s_v3)."
  type        = string
  default     = "Standard_E4ds_v4"
}

variable "query_node_count" {
  description = "Query pool nodes."
  type        = number
  default     = 1

  validation {
    condition     = var.query_node_count >= 1 && floor(var.query_node_count) == var.query_node_count
    error_message = "query_node_count must be a whole number of at least 1."
  }
}

variable "query_os_disk_size_gb" {
  description = "Ephemeral OS disk of the query nodes, in GiB. It must fit the VM's cache or temp disk (100 fits Standard_E4ds_v4's 100 GiB cache). kubelet, and with it the query pods' spill directory, lives on it."
  type        = number
  default     = 100

  validation {
    condition     = var.query_os_disk_size_gb >= 30
    error_message = "query_os_disk_size_gb must be at least 30."
  }
}

variable "query_kubelet_disk_type" {
  description = "\"OS\" (kubelet on the ephemeral OS disk) or \"Temporary\" (kubelet, emptyDir and container images on the VM's temp disk). Changing it recreates the pool's nodes."
  type        = string
  default     = "OS"

  validation {
    condition     = contains(["OS", "Temporary"], var.query_kubelet_disk_type)
    error_message = "query_kubelet_disk_type must be \"OS\" or \"Temporary\"."
  }
}

# --- PostgreSQL ---------------------------------------------------------------

variable "db_sku" {
  description = "Flexible Server SKU. GP_Standard_D2ds_v5 allows 859 connections, 844 of them for users (Azure reserves 15). Where Azure allows Burstable in your subscription and region, B_Standard_B2s costs less and allows 429, 414 of them for users; francecentral refuses Burstable for some subscriptions (SkuNotAvailable). B_Standard_B1ms (50, 35 for users) is too few for the managers plus a catalog connection per query pod."
  type        = string
  default     = "GP_Standard_D2ds_v5"
}

variable "db_storage_mb" {
  description = "Flexible Server storage in MB."
  type        = number
  default     = 32768
}

variable "db_version" {
  description = "PostgreSQL major version."
  type        = string
  default     = "16"
}

# --- Object storage -----------------------------------------------------------

variable "object_storage_tier" {
  description = "\"standard\" (StorageV2 account) or \"high_performance\" (Premium block blob account: lower latency, higher price per GB)."
  type        = string
  default     = "standard"

  validation {
    condition     = contains(["standard", "high_performance"], var.object_storage_tier)
    error_message = "object_storage_tier must be \"standard\" or \"high_performance\"."
  }
}

variable "storage_replication_type" {
  description = "\"LRS\" or \"ZRS\" (check ZRS availability in your region, for Premium especially)."
  type        = string
  default     = "LRS"

  validation {
    condition     = contains(["LRS", "ZRS"], var.storage_replication_type)
    error_message = "storage_replication_type must be \"LRS\" or \"ZRS\"."
  }
}

# --- QoD ----------------------------------------------------------------------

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
  description = "CPU request given to query pods that declare none. 1 fits three query pods on the default Standard_E4ds_v4 query node."
  type        = string
  default     = "1"
}

variable "query_default_memory" {
  description = "Memory request given to query pods that declare none."
  type        = string
  default     = "4Gi"
}

# --- Exposure -----------------------------------------------------------------

variable "flightsql_allowed_cidrs" {
  description = "Who reaches Flight SQL (31338) and Quack (9494) through the Azure load balancer. Empty: nobody outside the cluster."
  type        = list(string)
  default     = []
}

variable "rest_ui_public" {
  description = "Expose 20900 to operator_cidr through a load balancer. False: kubectl port-forward."
  type        = bool
  default     = false
}

# --- TLS ----------------------------------------------------------------------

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

# --- Telemetry ----------------------------------------------------------------

variable "telemetry_destination" {
  description = "\"azure_monitor\" (Azure Monitor managed Prometheus for metrics, Application Insights for logs), \"in_cluster\" (Prometheus, Loki, Grafana in the cluster), \"otlp\", \"remote_write\" or \"none\"."
  type        = string
  default     = "azure_monitor"

  validation {
    condition     = contains(["azure_monitor", "in_cluster", "otlp", "remote_write", "none"], var.telemetry_destination)
    error_message = "telemetry_destination must be azure_monitor, in_cluster, otlp, remote_write or none."
  }
}

variable "log_retention_days" {
  description = "Log Analytics retention (azure_monitor), 30 to 730 days."
  type        = number
  default     = 30

  validation {
    condition     = var.log_retention_days >= 30 && var.log_retention_days <= 730
    error_message = "log_retention_days must be between 30 and 730."
  }
}

variable "monitoring_reader_ids" {
  description = "Entra object ids granted Monitoring Data Reader on the Azure Monitor workspace, to query its Prometheus endpoint (azure_monitor). The smoke test adds the signed-in user."
  type        = list(string)
  default     = []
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
