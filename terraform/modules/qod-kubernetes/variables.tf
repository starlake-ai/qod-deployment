# --- Release ------------------------------------------------------------------

variable "namespace" {
  description = "Namespace of the QoD managers and of the query pods they spawn. Created by this module."
  type        = string
  default     = "qod"

  validation {
    condition     = can(regex("^[a-z0-9]([-a-z0-9]{0,30}[a-z0-9])?$", var.namespace))
    error_message = "namespace must be a DNS label of at most 32 characters."
  }
}

variable "qod_version" {
  description = "QoD release. Pins the Helm chart version, which pins the manager and query node images."
  type        = string
  default     = "0.16.1"

  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+$", var.qod_version))
    error_message = "qod_version must be an exact release such as 0.16.1."
  }
}

variable "chart_repository" {
  description = "OCI repository holding the quack-on-demand chart. Change it only to use a mirror."
  type        = string
  default     = "oci://ghcr.io/starlake-ai/charts"
}

variable "manager_replicas" {
  description = "QoD managers. 2 or more turns on QoD's active-active HA mode."
  type        = number
  default     = 2

  validation {
    condition     = var.manager_replicas >= 1 && var.manager_replicas <= 10 && floor(var.manager_replicas) == var.manager_replicas
    error_message = "manager_replicas must be a whole number between 1 and 10."
  }
}

variable "admin_username" {
  description = "Admin user seeded on first boot."
  type        = string
  default     = "admin"
}

variable "admin_password" {
  description = "Admin password seeded on first boot. Empty: generated, read it with the admin_password_command output."
  type        = string
  default     = ""
  sensitive   = true

  validation {
    condition     = var.admin_password == "" || (length(var.admin_password) >= 12 && var.admin_password != "admin")
    error_message = "admin_password must be empty (generated) or at least 12 characters, and never \"admin\"."
  }
}

# --- Catalog ------------------------------------------------------------------

variable "postgres" {
  description = "PostgreSQL for the control plane and the DuckLake catalogs. user must own database and have CREATEDB, without superuser. cidr (one CIDR) narrows the managers' and query pods' egress on port to that range; empty: port to every address."
  type = object({
    host     = string
    port     = optional(number, 5432)
    user     = string
    database = optional(string, "qod")
    cidr     = optional(string, "")
  })

  validation {
    condition     = var.postgres.cidr == "" || can(cidrhost(var.postgres.cidr, 0))
    error_message = "postgres.cidr must be empty or one CIDR such as 192.0.2.0/24."
  }
}

variable "postgres_password" {
  description = "Password of postgres.user."
  type        = string
  sensitive   = true
}

# --- Storage ------------------------------------------------------------------

variable "data_path" {
  description = "Where DuckLake writes data files: s3://<bucket>/<prefix> with s3, or az://<container>/<prefix> (also azure://, abfss://) with azure. GCS: s3://<bucket>/<prefix> with s3.endpoint = \"storage.googleapis.com\" and HMAC keys."
  type        = string

  validation {
    condition     = !startswith(lower(var.data_path), "gs://")
    error_message = "gs:// is not supported: the chart drops the keys for it. Use s3://<bucket>/<prefix> with s3 = { endpoint = \"storage.googleapis.com\", region = \"auto\", url_style = \"path\" } and HMAC keys in s3_access_key and s3_secret_key."
  }

  # gs:// is left to the validation above, so it gets the S3 recipe alone.
  validation {
    condition     = startswith(lower(var.data_path), "gs://") || can(regex("^(s3|az|azure|abfss)://", var.data_path))
    error_message = "data_path must be an s3://, az://, azure:// or abfss:// URL."
  }
}

variable "s3" {
  description = "S3-compatible endpoint serving an s3:// data_path. Null with an Azure data_path."
  type = object({
    endpoint  = string
    region    = optional(string, "us-east-1")
    url_style = optional(string, "vhost")
    use_ssl   = optional(bool, true)
  })
  default = null

  validation {
    condition     = var.s3 == null ? true : contains(["path", "vhost"], var.s3.url_style)
    error_message = "s3.url_style must be \"path\" or \"vhost\"."
  }
}

variable "azure" {
  description = "Azure Blob storage serving an az://, azure:// or abfss:// data_path, signed by AKS Workload Identity: account_name is the storage account, client_id the user-assigned identity's client id. The identity needs a federated credential for the service_account output and \"Storage Blob Data Contributor\" on the container. Null with an s3:// data_path."
  type = object({
    account_name = string
    client_id    = string
  })
  default = null

  validation {
    condition     = var.azure == null ? true : can(regex("^[a-z0-9]{3,24}$", var.azure.account_name))
    error_message = "azure.account_name must be 3 to 24 lowercase letters or digits."
  }

  validation {
    condition     = var.azure == null ? true : var.azure.client_id != ""
    error_message = "azure.client_id must be the user-assigned identity's client id."
  }
}

variable "s3_access_key" {
  description = "S3 access key id. Empty together with s3_secret_key: the query pods sign with their credential chain (EKS Pod Identity, IRSA), and the module passes s3's endpoint, region, URL style and TLS flag as manager env, which the manager forwards to them."
  type        = string
  default     = ""
  sensitive   = true
}

variable "s3_static_credentials" {
  description = "Whether s3_access_key and s3_secret_key are set. Null: derived from s3_access_key being non-empty. Set it when the keys are generated in the same apply (unknown at plan time)."
  type        = bool
  default     = null
}

variable "s3_secret_key" {
  description = "S3 secret access key."
  type        = string
  default     = ""
  sensitive   = true
}

variable "service_account_annotations" {
  description = "Annotations of the QoD service account (the service_account output), which query pods also run under (IRSA, for example). With azure the module adds azure.workload.identity/client-id itself."
  type        = map(string)
  default     = {}
}

variable "manager_env" {
  description = "Extra environment variables of the QoD managers (the chart's env, which wins over its ConfigMap), for QoD settings the module does not model: PG_ADMIN_DB, for example, when the server's maintenance database is not named postgres. They are set on the managers only, and QoD does not forward them to its query pods, but the managers' QOD_K8S_*, QOD_NODE_* and QOD_AUTHZ_* settings shape the query pods they start: the manager re-emits QOD_NODE_ALLOW_COMMUNITY_EXTENSIONS, QOD_NODE_ALLOW_UNSIGNED_EXTENSIONS, QOD_NODE_AUTOINSTALL_KNOWN_EXTENSIONS, QOD_NODE_ALLOW_LOCAL_FILES, QOD_AUTHZ_DECIDE_TIMEOUT_MS and QOD_AUTHZ_CACHE_ENTRIES to every query pod, and unsigned or community extensions let user SQL run native code under the query pods' identity. Refused: every variable the chart sets (JAVA_OPTS excepted), the settings the module relies on or that s3, azure and postgres own (QOD_K8S_QUACK_PORT, QOD_K8S_POD_LABEL, QOD_K8S_RUN_AS_USER, QOD_K8S_SERVICE_TYPE, QOD_POD_TEMPLATE_ENABLED, the GCS and Azure connection string credentials, the proxy, Quack and on-demand ports and hosts, QOD_PG_EMBEDDED*, QOD_CONFIG_FILE), and any name containing PASSWORD, SECRET, TOKEN, PRIVATE, APIKEY, ACCESS_KEY, CONNECTION_STRING or JWT. Not for secrets: values land in Helm values."
  type        = map(string)
  default     = {}
  nullable    = false

  validation {
    condition     = alltrue([for k in keys(var.manager_env) : can(regex("^[A-Za-z_][A-Za-z0-9_]*$", k))])
    error_message = "manager_env keys must be environment variable names: letters, digits and _, not starting with a digit."
  }

  validation {
    condition     = length(setintersection(keys(var.manager_env), concat(local.chart_env_names, local.module_env_names))) == 0
    error_message = "manager_env may not set a variable the chart or the module sets or relies on: ${join(", ", sort(setintersection(keys(var.manager_env), concat(local.chart_env_names, local.module_env_names))))}."
  }

  validation {
    condition     = alltrue([for k in keys(var.manager_env) : !can(regex(local.secret_env_pattern, k))])
    error_message = "manager_env is not for secrets: values land in Helm values, so names containing PASSWORD, SECRET, TOKEN, PRIVATE, API_KEY, ACCESS_KEY, CONNECTION_STRING or JWT are refused."
  }
}

# --- Exposure -----------------------------------------------------------------

variable "flightsql_allowed_cidrs" {
  description = "CIDRs allowed to reach Flight SQL (31338) and the DuckDB Quack front door (9494). Empty: no client Service is created."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for c in var.flightsql_allowed_cidrs : can(cidrhost(c, 0))])
    error_message = "Every flightsql_allowed_cidrs entry must be a CIDR such as 198.51.100.0/24."
  }
}

variable "rest_ui_public" {
  description = "Expose the REST API and admin UI (20900) through a Service open to operator_cidr only. False: use kubectl port-forward."
  type        = bool
  default     = false
}

variable "operator_cidr" {
  description = "Operator range allowed to reach 20900 when rest_ui_public is true."
  type        = string
  default     = ""

  validation {
    condition     = var.operator_cidr == "" || can(cidrhost(var.operator_cidr, 0))
    error_message = "operator_cidr must be empty or a CIDR such as 203.0.113.4/32."
  }
}

variable "lb_service_type" {
  description = "\"LoadBalancer\", or \"NodePort\" on clusters without a load balancer implementation."
  type        = string
  default     = "LoadBalancer"

  validation {
    condition     = contains(["LoadBalancer", "NodePort"], var.lb_service_type)
    error_message = "lb_service_type must be \"LoadBalancer\" or \"NodePort\"."
  }
}

variable "lb_annotations" {
  description = "Annotations of the client and admin Services (cloud load balancer settings)."
  type        = map(string)
  default     = {}
}

variable "lb_snat_cidrs" {
  description = "Addresses a source-NATing load balancer delivers client traffic from (OVH MKS Octavia: the external IP of the cluster's k8s-cluster-<id> gateway). With lb_service_type = LoadBalancer, the client policy admits them on Flight SQL and Quack, and the admin policy on 20900 when rest_ui_public is on; loadBalancerSourceRanges stays flightsql_allowed_cidrs and operator_cidr. The trade-off: the pods then no longer tell clients apart, the load balancer's allow-list is the only client filter, and the address is shared by every load balancer of the cluster. Leave empty where the load balancer keeps the client IP."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for c in var.lb_snat_cidrs : can(cidrhost(c, 0))])
    error_message = "Every lb_snat_cidrs entry must be a CIDR such as 203.0.113.9/32."
  }
}

variable "client_extra_peers" {
  description = "In-cluster pods trusted to forward client traffic (k3s ServiceLB pods, an in-cluster proxy). They are admitted to Flight SQL and Quack, and to 20900 when rest_ui_public is on: list forwarders only, never ordinary client pods (those use the qod.starlake.ai/client=true label). Each entry needs at least one label map."
  type = list(object({
    namespace_labels = optional(map(string), {})
    pod_labels       = optional(map(string), {})
  }))
  default = []

  validation {
    condition     = alltrue([for p in var.client_extra_peers : length(p.namespace_labels) + length(p.pod_labels) > 0])
    error_message = "Every client_extra_peers entry needs namespace_labels or pod_labels: an empty peer would admit every pod."
  }
}

# --- TLS ----------------------------------------------------------------------

variable "tls_mode" {
  description = "\"self-signed\": Terraform generates one certificate for every manager (pin it in DuckDB). \"provided\": tls_cert_pem and tls_key_pem."
  type        = string
  default     = "self-signed"

  validation {
    condition     = contains(["self-signed", "provided"], var.tls_mode)
    error_message = "tls_mode must be \"self-signed\" or \"provided\"."
  }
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

# --- Query pods ---------------------------------------------------------------

variable "query_default_cpu" {
  description = "CPU request injected into containers that declare none (QoD's query pods), so the scheduler spreads them."
  type        = string
  default     = "2"
}

variable "query_default_memory" {
  description = "Memory request injected into containers that declare none."
  type        = string
  default     = "8Gi"
}

# --- Network policy -----------------------------------------------------------

variable "kube_api" {
  description = "Where the managers reach the Kubernetes API (they create query pods). Narrow cidrs to the API server addresses when you know them. A CIDR holding 169.254.169.254 (the default 0.0.0.0/0) excludes that instance metadata address."
  type = object({
    cidrs = list(string)
    ports = list(number)
  })
  default = {
    cidrs = ["0.0.0.0/0"]
    ports = [443, 6443]
  }

  validation {
    condition     = length(var.kube_api.cidrs) > 0
    error_message = "kube_api.cidrs must not be empty: a NetworkPolicy egress rule without destinations opens the ports to every address."
  }

  validation {
    condition     = alltrue([for c in var.kube_api.cidrs : can(cidrhost(c, 0))])
    error_message = "Every kube_api.cidrs entry must be a CIDR such as 192.0.2.10/32."
  }
}

variable "object_store_cidrs" {
  description = "Ranges the query pods reach the object store in, on 443. Empty: 443 to every address. With azure, include Entra ID (login.microsoftonline.com) too: the query pods fetch their token there. The managers read no data file."
  type        = list(string)
  default     = []
  nullable    = false

  validation {
    condition     = alltrue([for c in var.object_store_cidrs : can(cidrhost(c, 0))])
    error_message = "Every object_store_cidrs entry must be a CIDR such as 198.51.100.0/24."
  }
}

variable "extra_egress" {
  description = "Extra egress opened to managers and query pods, for stores the chart's policies do not cover (a non-443 S3 port, for example). An entry with no cidrs and no labels opens its port to every IPv4 address (0.0.0.0/0) except the instance metadata service 169.254.169.254, which query pods never reach, and to every pod in every namespace (a second peer, because Cilium does not match pods with CIDR rules); so does any CIDR holding that address. Only an explicit 169.254.169.254/32 entry opens it."
  type = list(object({
    port             = number
    cidrs            = optional(list(string), [])
    namespace_labels = optional(map(string), {})
    pod_labels       = optional(map(string), {})
  }))
  default = []

  validation {
    condition     = alltrue(flatten([for r in var.extra_egress : [for c in r.cidrs : can(cidrhost(c, 0))]]))
    error_message = "Every extra_egress cidrs entry must be a CIDR."
  }
}

# --- Telemetry ----------------------------------------------------------------

variable "telemetry_destination" {
  description = "\"in_cluster\" (Prometheus, Loki, Grafana in the cluster), \"otlp\", \"remote_write\", \"cloudwatch\" (EKS), \"google_cloud\" (GKE), \"azure_monitor\" (AKS), \"ovh\" (OVH MKS: Prometheus and Grafana in the cluster, logs to Logs Data Platform or Loki) or \"none\"."
  type        = string
  default     = "none"

  validation {
    condition     = contains(["in_cluster", "otlp", "remote_write", "cloudwatch", "google_cloud", "azure_monitor", "ovh", "none"], var.telemetry_destination)
    error_message = "telemetry_destination must be in_cluster, otlp, remote_write, cloudwatch, google_cloud, azure_monitor, ovh or none."
  }
}

variable "telemetry_namespace" {
  description = "Namespace of the collector (and of Prometheus, Loki, Grafana with in_cluster and ovh). Empty: \"<namespace>-telemetry\"."
  type        = string
  default     = ""
}

variable "telemetry_otlp" {
  description = "OTLP/HTTP endpoint for telemetry_destination = \"otlp\", for example https://otlp.example.com."
  type = object({
    endpoint = string
  })
  default = null
}

variable "telemetry_otlp_headers" {
  description = "Headers sent to the OTLP endpoint (authentication). Values are stored in a Secret."
  type        = map(string)
  default     = {}
  sensitive   = true
}

variable "telemetry_remote_write" {
  description = "Prometheus remote_write URL (and optional Loki base URL) for telemetry_destination = \"remote_write\". Usernames enable basic auth."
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

variable "telemetry_cloudwatch" {
  description = "CloudWatch settings for telemetry_destination = \"cloudwatch\". Logs go to log_group (empty: /qod/<namespace>), one stream per pod; metrics are EMF events in <log_group>/metrics, under the metrics_namespace CloudWatch namespace. Both groups, log_group and <log_group>/metrics, must exist: create them in the stack, with their retention. The collector signs with the default AWS chain: give collector_service_account a Pod Identity association (or IRSA role) allowed logs:CreateLogStream, logs:PutLogEvents, logs:DescribeLogGroups and logs:DescribeLogStreams on both, and no logs:CreateLogGroup."
  type = object({
    region            = string
    log_group         = optional(string, "")
    metrics_namespace = optional(string, "QoD")
  })
  default = null

  validation {
    condition     = var.telemetry_cloudwatch == null ? true : can(regex("^[a-z]{2}(-[a-z]+)+-[0-9]+$", var.telemetry_cloudwatch.region))
    error_message = "telemetry_cloudwatch.region must be an AWS region such as eu-west-3."
  }
}

variable "telemetry_google_cloud" {
  description = "Google Cloud settings for telemetry_destination = \"google_cloud\": metrics go to Managed Service for Prometheus, logs to Cloud Logging, in project_id. The collector signs with Application Default Credentials (Workload Identity): grant collector_service_account roles/monitoring.metricWriter and roles/logging.logWriter."
  type = object({
    project_id = string
  })
  default = null
}

variable "telemetry_azure_monitor" {
  description = "Azure Monitor settings for telemetry_destination = \"azure_monitor\". metrics_ingestion_url is the Azure Monitor workspace's full remote-write URL (<data collection endpoint>/dataCollectionRules/<rule immutable id>/streams/Microsoft-PrometheusMetrics/api/v1/write?api-version=2023-04-24); client_id is the collector's user-assigned identity, federated with collector_service_account and holding Monitoring Metrics Publisher on the rule and on Application Insights. Logs go to Application Insights (telemetry_app_insights_connection_string)."
  type = object({
    metrics_ingestion_url = string
    client_id             = string
  })
  default = null

  validation {
    condition     = var.telemetry_azure_monitor == null ? true : startswith(var.telemetry_azure_monitor.metrics_ingestion_url, "https://")
    error_message = "telemetry_azure_monitor.metrics_ingestion_url must be an https:// URL."
  }
}

variable "telemetry_app_insights_connection_string" {
  description = "Application Insights connection string, telemetry_destination = \"azure_monitor\". Stored in the telemetry Secret, never in Helm values."
  type        = string
  default     = ""
  sensitive   = true
}

variable "telemetry_ldp" {
  description = "OVH Logs Data Platform input for telemetry_destination = \"ovh\": host is the cluster's syslog endpoint (for example gra1.logs.ovh.com), port its RFC 5424 TLS port. Null: logs go to the in-cluster Loki."
  type = object({
    host = string
    port = optional(number, 6514)
  })
  default = null
}

variable "telemetry_ldp_token" {
  description = "Write token (X-OVH-TOKEN) of the Logs Data Platform stream. Stored in the telemetry Secret, never in Helm values."
  type        = string
  default     = ""
  sensitive   = true
}

variable "telemetry_service_account_annotations" {
  description = "Extra annotations of the collector's service account (collector_service_account), for example iam.gke.io/gcp-service-account on GKE."
  type        = map(string)
  default     = {}
}

variable "telemetry_pod_labels" {
  description = "Extra labels of the collector pods, for example azure.workload.identity/use = \"true\"."
  type        = map(string)
  default     = {}
}

variable "storage_class" {
  description = "Storage class of the Prometheus and Loki volumes. Empty: the cluster default."
  type        = string
  default     = ""
}

variable "metrics_retention" {
  description = "Prometheus retention, in_cluster and ovh."
  type        = string
  default     = "15d"
}

variable "logs_retention" {
  description = "Loki retention, in_cluster and ovh."
  type        = string
  default     = "7d"
}

variable "prometheus_volume_size" {
  description = "Prometheus volume size, in_cluster and ovh."
  type        = string
  default     = "20Gi"
}

variable "loki_volume_size" {
  description = "Loki volume size, in_cluster and ovh."
  type        = string
  default     = "10Gi"
}
