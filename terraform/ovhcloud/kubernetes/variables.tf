# --- Project and cluster ----------------------------------------------------------

variable "service_name" {
  description = "OVHcloud Public Cloud project ID (the 32-character hex id, not the display name). Keep it out of committed files: TF_VAR_service_name or an untracked tfvars."
  type        = string

  validation {
    condition     = can(regex("^[0-9a-f]{32}$", var.service_name))
    error_message = "service_name must be the 32-character hex id of the Public Cloud project."
  }
}

variable "name" {
  description = "Name prefix of the cluster, node pools, network, database and bucket."
  type        = string
  default     = "qod-mks"

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{0,18}[a-z0-9]$", var.name))
    error_message = "name must be 2 to 20 lower-case letters, digits or hyphens, starting with a letter (node pool names refuse \"_\")."
  }
}

variable "region" {
  description = "MKS region, upper case. GRA9 (default), SBG5, DE1, UK1, WAW1, BHS5 run the Free plan; RBX-A, EU-WEST-PAR, EU-SOUTH-MIL and AP-SOUTH-MUM-1 the Standard plan."
  type        = string
  default     = "GRA9"

  validation {
    condition     = upper(var.region) == var.region
    error_message = "region must be upper case, for example GRA9."
  }
}

variable "plan" {
  description = "MKS plan: \"free\" or \"standard\". Each region offers one of them (see region)."
  type        = string
  default     = "free"

  validation {
    condition     = contains(["free", "standard"], var.plan)
    error_message = "plan must be \"free\" or \"standard\"."
  }
}

variable "availability_zone" {
  description = "Zone of both node pools in a 3-AZ region (EU-WEST-PAR, EU-SOUTH-MIL), for example eu-west-par-a. Empty elsewhere."
  type        = string
  default     = ""
}

variable "kubernetes_version" {
  description = "Kubernetes minor version, for example 1.36. Empty: the latest MKS offers."
  type        = string
  default     = ""
}

variable "network_cidr" {
  description = "CIDR of the vRack subnet holding the nodes, the database and the load balancers. Must stay clear of the MKS ranges 10.2.0.0/16 (pods, Free), 10.240.0.0/13 (pods, Standard) and 10.3.0.0/16 (services): a range in 192.168.0.0/16 or 172.16.0.0/12."
  type        = string
  default     = "192.168.144.0/24"

  validation {
    condition = try(
      can(cidrhost(var.network_cidr, 0)) &&
      can(regex("^(192\\.168\\.|172\\.(1[6-9]|2[0-9]|3[01])\\.)", var.network_cidr)) &&
      tonumber(split("/", var.network_cidr)[1]) >= 16 &&
      tonumber(split("/", var.network_cidr)[1]) <= 27,
      false,
    )
    error_message = "network_cidr must be a /16 to /27 range inside 192.168.0.0/16 or 172.16.0.0/12 (MKS reserves 10.2.0.0/16, 10.3.0.0/16 and 10.240.0.0/13)."
  }
}

variable "vlan_id" {
  description = "vRack VLAN of the private network. The single-node (142) and fleet (143) stacks use other defaults, so all three can share a project."
  type        = number
  default     = 144
}

variable "gateway_model" {
  description = "Size of the Public Cloud Gateway on the subnet (s, m or l). On the Free plan only the load balancers' floating IPs use it; Standard-plan nodes egress through it."
  type        = string
  default     = "s"

  validation {
    condition     = contains(["s", "m", "l"], var.gateway_model)
    error_message = "gateway_model must be s, m or l."
  }
}

variable "system_pool" {
  description = "Node pool of the managers, the collector, Prometheus, Loki and Grafana. The default fits the default 44 GB RAM quota of GRA9 with the query pool; use nodes = 2 for managers on two machines once the quota allows it."
  type = object({
    flavor = optional(string, "c3-8")
    nodes  = optional(number, 1)
  })
  default = {}

  validation {
    condition     = var.system_pool.nodes >= 1 && floor(var.system_pool.nodes) == var.system_pool.nodes
    error_message = "system_pool.nodes must be a whole number of at least 1."
  }
}

variable "query_pool" {
  description = "Node pool of the query pods, labelled qod.starlake.ai/pool=query and tainted qod.starlake.ai/query=true:NoSchedule. Query pods spill to the node's root disk: pick a non-flex flavor (c3-32 and b3-64: 400 GB)."
  type = object({
    flavor = optional(string, "c3-32")
    nodes  = optional(number, 1)
  })
  default = {}

  validation {
    condition     = !endswith(var.query_pool.flavor, "-flex") && !startswith(var.query_pool.flavor, "i1-")
    error_message = "query_pool.flavor must not be a -flex or i1 flavor: their root disk is 50 GB, and query pods spill there."
  }

  validation {
    condition     = var.query_pool.nodes >= 1 && floor(var.query_pool.nodes) == var.query_pool.nodes
    error_message = "query_pool.nodes must be a whole number of at least 1."
  }
}

# --- Catalog ----------------------------------------------------------------------

variable "db_region" {
  description = "Region of the database node. Empty: the datacenter of region (GRA for GRA9, RBX for RBX-A; EU-WEST-PAR and EU-SOUTH-MIL as they are)."
  type        = string
  default     = ""
}

variable "db_plan" {
  description = "Managed PostgreSQL plan. essential = 1 node, no HA."
  type        = string
  default     = "essential"
}

variable "db_flavor" {
  description = "Managed PostgreSQL node flavor. db1-15 allows about 375 connections."
  type        = string
  default     = "db1-15"
}

variable "db_version" {
  description = "PostgreSQL major version."
  type        = string
  default     = "16"
}

variable "db_deletion_protection" {
  description = "Refuse to destroy the database (and the catalogs in it). Set false before terraform destroy."
  type        = bool
  default     = true
}

# --- Object storage ---------------------------------------------------------------

variable "s3_region" {
  description = "Object Storage region, lower case, in the same location as region (gra for GRA9)."
  type        = string
  default     = "gra"

  validation {
    condition     = lower(var.s3_region) == var.s3_region
    error_message = "s3_region must be lower case, for example gra."
  }
}

variable "object_storage_tier" {
  description = "\"standard\" (endpoint s3.<region>.io.cloud.ovh.net) or \"high_performance\" (s3.<region>.perf.cloud.ovh.net: every file QoD writes lands in the High Performance class). 1-AZ regions only."
  type        = string
  default     = "standard"

  validation {
    condition     = contains(["standard", "high_performance"], var.object_storage_tier)
    error_message = "object_storage_tier must be \"standard\" or \"high_performance\"."
  }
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

# --- Exposure ---------------------------------------------------------------------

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
  description = "Annotations of the client and admin Services (loadbalancer.openstack.org/*). Never proxy-protocol: QoD does not parse PROXY headers."
  type        = map(string)
  default     = {}
}

variable "lb_snat_cidrs" {
  description = "Addresses the Octavia load balancer delivers clients from, admitted by the client and admin NetworkPolicies. Null: network_cidr (with vRack the load balancer reaches the nodes from its port in that subnet). [] turns it off."
  type        = list(string)
  default     = null

  validation {
    condition     = alltrue([for c in coalesce(var.lb_snat_cidrs, []) : can(cidrhost(c, 0))])
    error_message = "Every lb_snat_cidrs entry must be a CIDR such as 192.168.144.0/24."
  }
}

variable "kube_api" {
  description = "Where the managers reach the Kubernetes API. MKS serves the kubernetes endpoint at 10.3.0.1:6443 on every node (validated on the Free plan); check kubectl get endpoints kubernetes on a Standard cluster."
  type = object({
    cidrs = list(string)
    ports = list(number)
  })
  default = {
    cidrs = ["10.3.0.1/32"]
    ports = [443, 6443]
  }
}

# --- TLS --------------------------------------------------------------------------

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
  description = "\"ovh\" (Prometheus and Grafana in the cluster; logs to Logs Data Platform with telemetry_ldp, else to Loki in the cluster), \"in_cluster\", \"otlp\", \"remote_write\" or \"none\"."
  type        = string
  default     = "ovh"

  validation {
    condition     = contains(["ovh", "in_cluster", "otlp", "remote_write", "none"], var.telemetry_destination)
    error_message = "telemetry_destination must be ovh, in_cluster, otlp, remote_write or none."
  }
}

variable "telemetry_ldp" {
  description = "Logs Data Platform input: the cluster host (gra1.logs.ovh.com, shown in the stream's Connection info) and the RFC 5424 syslog TLS port. With telemetry_ldp_token, logs go there instead of Loki."
  type = object({
    host = string
    port = optional(number, 6514)
  })
  default = null
}

variable "telemetry_ldp_token" {
  description = "Write token (X-OVH-TOKEN) of the LDP stream. Stored in a Secret, never in Helm values."
  type        = string
  default     = ""
  sensitive   = true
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

variable "storage_class" {
  description = "Storage class of the Prometheus and Loki volumes. csi-cinder-high-speed was validated; the cluster default is csi-cinder-high-speed-gen2."
  type        = string
  default     = "csi-cinder-high-speed"
}

variable "metrics_retention" {
  description = "Prometheus retention."
  type        = string
  default     = "15d"
}

variable "logs_retention" {
  description = "Loki retention (without LDP)."
  type        = string
  default     = "7d"
}
