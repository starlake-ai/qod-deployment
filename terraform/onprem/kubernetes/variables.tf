# --- Cluster ------------------------------------------------------------------

variable "kubeconfig_path" {
  description = "Kubeconfig of the target cluster."
  type        = string
  default     = "~/.kube/config"
}

variable "kube_context" {
  description = "Kubeconfig context. Empty: the current context."
  type        = string
  default     = ""
}

variable "distribution" {
  description = "\"k3s\" or \"generic\" (kubeadm, Rancher, OpenShift, Talos...). Sets storage, replica and exposure defaults."
  type        = string

  validation {
    condition     = contains(["k3s", "generic"], var.distribution)
    error_message = "distribution must be \"k3s\" or \"generic\"."
  }
}

variable "namespace" {
  description = "Namespace of QoD."
  type        = string
  default     = "qod"
}

variable "data_namespace" {
  description = "Namespace of the bundled PostgreSQL and SeaweedFS."
  type        = string
  default     = "qod-data"
}

variable "storage_class" {
  description = "Storage class of every volume. Empty: local-path on k3s; required on generic."
  type        = string
  default     = ""
}

# --- QoD ----------------------------------------------------------------------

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

variable "query_node_selector" {
  description = "Labels of the nodes meant for query pods. Echoed in query_pool_placement for your pool cohorts."
  type        = map(string)
  default     = {}
}

variable "query_tolerations" {
  description = "Taints those nodes carry. Echoed in query_pool_placement."
  type = list(object({
    key      = string
    operator = optional(string, "Equal")
    value    = optional(string, "")
    effect   = optional(string, "NoSchedule")
  }))
  default = []
}

# --- PostgreSQL ---------------------------------------------------------------

variable "postgres_mode" {
  description = "\"bundled\" (CloudNativePG in the cluster) or \"external\"."
  type        = string
  default     = "bundled"

  validation {
    condition     = contains(["bundled", "external"], var.postgres_mode)
    error_message = "postgres_mode must be \"bundled\" or \"external\"."
  }
}

variable "postgres_instances" {
  description = "Bundled PostgreSQL instances. 0: 1 on k3s, 2 on generic."
  type        = number
  default     = 0
}

variable "postgres_volume_size" {
  description = "Bundled PostgreSQL volume size per instance."
  type        = string
  default     = "20Gi"
}

variable "postgres_pod_cidrs" {
  description = "Extra source ranges the bundled PostgreSQL accepts on 5432, besides the QoD namespace. A query pod opens its catalog connection once, as soon as it starts, and k3s admits a new pod by namespace only about a second later, so on k3s the default is the k3s cluster-cidr (10.42.0.0/16). With that range, every pod in every namespace of the cluster can open a connection to 5432; logging in still needs the generated password. [] opts out on k3s (new query pods may then start without their catalog). null: that k3s default, none on generic. Set it if your k3s uses another --cluster-cidr."
  type        = list(string)
  default     = null

  validation {
    condition     = alltrue([for c in coalesce(var.postgres_pod_cidrs, []) : can(cidrhost(c, 0))])
    error_message = "postgres_pod_cidrs must hold CIDR ranges such as 10.42.0.0/16."
  }
}

variable "external_postgres" {
  description = "External PostgreSQL. user must own database and have CREATEDB, without superuser."
  type = object({
    host     = string
    port     = optional(number, 5432)
    user     = string
    database = optional(string, "qod")
  })
  default = null
}

variable "external_postgres_password" {
  description = "Password of external_postgres.user."
  type        = string
  default     = ""
  sensitive   = true
}

# --- Object store -------------------------------------------------------------

variable "object_store_mode" {
  description = "\"bundled\" (SeaweedFS in the cluster) or \"external\" (any S3-compatible endpoint)."
  type        = string
  default     = "bundled"

  validation {
    condition     = contains(["bundled", "external"], var.object_store_mode)
    error_message = "object_store_mode must be \"bundled\" or \"external\"."
  }
}

variable "object_storage_tier" {
  description = "\"standard\", or \"high_performance\": bundled SeaweedFS volumes on fast_storage_class. Ignored with an external store."
  type        = string
  default     = "standard"

  validation {
    condition     = contains(["standard", "high_performance"], var.object_storage_tier)
    error_message = "object_storage_tier must be \"standard\" or \"high_performance\"."
  }
}

variable "fast_storage_class" {
  description = "NVMe-backed storage class (OpenEBS LocalPV, TopoLVM, local-path on NVMe) for object_storage_tier = high_performance."
  type        = string
  default     = ""
}

variable "s3_volume_size" {
  description = "Size of each bundled SeaweedFS volume server's disk."
  type        = string
  default     = "100Gi"
}

variable "bucket_name" {
  description = "Bucket created in the bundled SeaweedFS."
  type        = string
  default     = "qod-ducklake"
}

variable "external_s3" {
  description = "External S3-compatible store (Ceph RGW, MinIO, an appliance)."
  type = object({
    endpoint  = string
    bucket    = string
    region    = optional(string, "us-east-1")
    url_style = optional(string, "path")
    use_ssl   = optional(bool, true)
  })
  default = null
}

variable "external_s3_access_key" {
  description = "Access key of the external store."
  type        = string
  default     = ""
  sensitive   = true
}

variable "external_s3_secret_key" {
  description = "Secret key of the external store."
  type        = string
  default     = ""
  sensitive   = true
}

# --- Exposure -----------------------------------------------------------------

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

variable "operator_cidr" {
  description = "Your range, for rest_ui_public."
  type        = string
  default     = ""
}

variable "lb_annotations" {
  description = "Annotations of the client and admin Services, for the cloud load balancer. EKS: { \"service.beta.kubernetes.io/aws-load-balancer-type\" = \"nlb\" }, since the default Classic LB hides the client IP from the NetworkPolicy."
  type        = map(string)
  default     = {}
}

variable "lb_snat_cidrs" {
  description = "Addresses a source-NATing load balancer delivers client traffic from (OVH MKS: the external IP of the cluster's k8s-cluster-<id> gateway). With lb_service_type = LoadBalancer only, the client policy admits them on Flight SQL and Quack, and the admin one on 20900 with rest_ui_public; loadBalancerSourceRanges is unchanged. The trade-off: the pods then no longer tell clients apart, loadBalancerSourceRanges at the load balancer is the only client filter, and the address is shared by every load balancer of the cluster. Leave empty where the load balancer keeps the client IP."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for c in var.lb_snat_cidrs : can(cidrhost(c, 0))])
    error_message = "Every lb_snat_cidrs entry must be a CIDR such as 203.0.113.9/32."
  }
}

variable "lb_service_type" {
  description = "\"LoadBalancer\" (k3s ServiceLB, MetalLB, kube-vip) or \"NodePort\". Empty: LoadBalancer."
  type        = string
  default     = ""

  validation {
    condition     = contains(["", "LoadBalancer", "NodePort"], var.lb_service_type)
    error_message = "lb_service_type must be empty, \"LoadBalancer\" or \"NodePort\"."
  }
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
  description = "\"in_cluster\" (Prometheus, Loki, Grafana here), \"otlp\", \"remote_write\" or \"none\"."
  type        = string
  default     = "in_cluster"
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
