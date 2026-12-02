locals {
  telemetry_charts = {
    otel       = "0.184.1"
    prometheus = "31.0.1"
    loki       = "7.7.0"
    grafana    = "10.5.15"
  }
  collector_image_tag = "0.166.0"
  # The collector chart's fullname for release "qod-otel", which names its
  # service account.
  collector_service_account = "qod-otel-opentelemetry-collector"

  dest = var.telemetry_destination
  tns  = local.telemetry_namespace

  # ovh is in_cluster for metrics (OVH has no metrics ingestion API). Its logs
  # go to Logs Data Platform when telemetry_ldp is set, else to Loki.
  ldp             = local.dest == "ovh" && var.telemetry_ldp != null
  prometheus_here = contains(["in_cluster", "ovh"], local.dest) # Prometheus and Grafana
  loki_here       = local.dest == "in_cluster" || (local.dest == "ovh" && !local.ldp)

  prometheus_url = "http://qod-prometheus-server.${local.tns}.svc"
  loki_url       = "http://qod-loki.${local.tns}.svc:3100"

  otlp_header_names = nonsensitive(sort(keys(var.telemetry_otlp_headers)))
  rw                = var.telemetry_remote_write
  rw_auth           = try(local.rw.username, "") != ""
  rw_loki           = try(local.rw.loki_url, "") != ""
  rw_loki_auth      = try(local.rw.loki_username, "") != ""

  cw           = var.telemetry_cloudwatch
  cw_log_group = try(local.cw.log_group, "") != "" ? local.cw.log_group : "/qod/${var.namespace}"
  # The series CloudWatch receives, and the dimensions of each: an allow-list,
  # since every distinct dimension set is a billed custom metric. The labels
  # are QoD 0.16.1's own tags (StatementInstruments, RoutingInstruments,
  # MaintenanceMetrics, MetricsBindings; never node_id). Selectors are name
  # prefixes, so they hold whether or not the receiver keeps unit suffixes,
  # and use [.] rather than an escaped dot, which OTTL strings refuse.
  cw_qod_declarations = [
    { dimensions = [["tenant", "pool", "status"]], metric_name_selectors = ["^statements"] },
    { dimensions = [["tenant", "pool"]], metric_name_selectors = ["^statement_duration", "^routing_load_ratio"] },
    { dimensions = [["tenant", "pool", "outcome"]], metric_name_selectors = ["^routing_decisions"] },
    { dimensions = [["tenant", "pool", "result"]], metric_name_selectors = ["^routing_tables", "^routing_placements"] },
    { dimensions = [["tenant", "tenant_db", "result"]], metric_name_selectors = ["^qod_maint_runs"] },
    { dimensions = [["tenant", "tenant_db"]], metric_name_selectors = ["^qod_maint_(duration|bytes_reclaimed|files_compacted|snapshots_expired)"] },
    { dimensions = [["tenant", "pool", "role"]], metric_name_selectors = ["^node_(healthy|draining|in_flight|ewma_latency|duckdb_)", "^pool_nodes"] },
    { dimensions = [["pod"]], metric_name_selectors = ["^flightsql_sessions_", "^jvm_threads_live", "^jvm_gc_pause", "^process_uptime"] },
    { dimensions = [["pod", "area"]], metric_name_selectors = ["^jvm_memory_used"] },
  ]
  cw_kubelet_declarations = [
    { dimensions = [["k8s.namespace.name", "k8s.pod.name"]], metric_name_selectors = ["^k8s[.]pod[.](cpu[.]usage|memory[.]working_set)$"] },
  ]
  cw_allowed = join("|", flatten(concat(local.cw_qod_declarations, local.cw_kubelet_declarations)[*].metric_name_selectors))
  am         = var.telemetry_azure_monitor

  in_cluster_exporters = {
    prometheus_remote_write = {
      endpoint                         = "${local.prometheus_url}/api/v1/write"
      resource_to_telemetry_conversion = { enabled = true }
    }
    "otlp_http/logs" = { logs_endpoint = "${local.loki_url}/otlp/v1/logs" }
  }

  exporters = {
    in_cluster = local.in_cluster_exporters
    # Built for every destination with try(), so no conditional mixes object
    # shapes (Terraform rejects that); only exporters[dest] reaches the collector.
    otlp = {
      otlp_http = {
        endpoint = try(var.telemetry_otlp.endpoint, "")
        headers  = { for i, n in local.otlp_header_names : n => "$${env:OTLP_HEADER_${i}}" }
      }
    }
    remote_write = merge(
      {
        prometheus_remote_write = merge(
          { endpoint = try(local.rw.url, ""), resource_to_telemetry_conversion = { enabled = true } },
          local.rw_auth ? { auth = { authenticator = "basic_auth/metrics" } } : {},
        )
      },
      local.rw_loki ? {
        "otlp_http/logs" = merge(
          { logs_endpoint = "${trimsuffix(try(local.rw.loki_url, ""), "/")}/otlp/v1/logs" },
          local.rw_loki_auth ? { auth = { authenticator = "basic_auth/logs" } } : {},
        )
      } : {},
    )
    # The default AWS chain: EKS Pod Identity (or IRSA) on the collector's
    # service account. Metrics are EMF log events that CloudWatch turns into
    # metrics, so no cloudwatch:PutMetricData. Both log groups must exist (the
    # stack creates them): an exporter only creates a missing group when its
    # role may, and the module grants nothing.
    #
    # Each pipeline has its own exporter, whose metric_declarations turn the
    # allowed series into metrics with the declared dimensions only; other
    # labels stay in the log event, and NoDimensionRollup adds no rolled-up
    # copies. awsemf would still write an undeclared series as an EMF log
    # event (billed ingestion): filter/cloudwatch drops it first.
    cloudwatch = {
      # QoD's own series.
      "awsemf/qod" = {
        region                           = try(local.cw.region, "")
        namespace                        = try(local.cw.metrics_namespace, "QoD")
        log_group_name                   = "${local.cw_log_group}/metrics"
        log_stream_name                  = "$${env:K8S_NODE_NAME}-qod" # one stream per agent
        dimension_rollup_option          = "NoDimensionRollup"
        resource_to_telemetry_conversion = { enabled = true }
        metric_declarations              = local.cw_qod_declarations
      }
      # Kubelet stats: CPU and memory of each QoD pod.
      "awsemf/kubelet" = {
        region                           = try(local.cw.region, "")
        namespace                        = try(local.cw.metrics_namespace, "QoD")
        log_group_name                   = "${local.cw_log_group}/metrics"
        log_stream_name                  = "$${env:K8S_NODE_NAME}-kubelet"
        dimension_rollup_option          = "NoDimensionRollup"
        resource_to_telemetry_conversion = { enabled = true }
        metric_declarations              = local.cw_kubelet_declarations
      }
      awscloudwatchlogs = {
        region          = try(local.cw.region, "")
        log_group_name  = local.cw_log_group
        log_stream_name = "{PodName}" # k8s.pod.name, set by the file_log container parser
      }
    }
    # Application Default Credentials: GKE Workload Identity on the
    # collector's service account. location and cluster come from the
    # resource_detection/gcp processor.
    google_cloud = {
      googlemanagedprometheus = {
        project = try(var.telemetry_google_cloud.project_id, "")
        # Kubelet stats carry no service.name or service.instance.id, which
        # make GMP's target: the pod and container labels keep them apart.
        metric = { resource_filters = [{ prefix = "k8s." }] }
      }
      googlecloud = {
        project = try(var.telemetry_google_cloud.project_id, "")
        log     = { default_log_name = "qod" }
      }
    }
    # Both sign with azure_auth (Workload Identity, scope monitor.azure.com).
    azure_monitor = {
      prometheus_remote_write = {
        endpoint                         = try(local.am.metrics_ingestion_url, "")
        auth                             = { authenticator = "azure_auth" }
        resource_to_telemetry_conversion = { enabled = true }
      }
      azure_monitor = {
        connection_string = "$${env:APPLICATIONINSIGHTS_CONNECTION_STRING}"
        auth              = { authenticator = "azure_auth" }
      }
    }
    ovh = merge(
      { prometheus_remote_write = local.in_cluster_exporters.prometheus_remote_write },
      local.ldp ? {} : { "otlp_http/logs" = local.in_cluster_exporters["otlp_http/logs"] },
      # RFC 5424 over TLS with the system CAs, newline-framed like OVH's
      # syslog-ng recipe. The message comes from record attributes, which
      # transform/ldp sets.
      local.ldp ? {
        "syslog/ldp" = {
          endpoint = try(var.telemetry_ldp.host, "")
          port     = try(var.telemetry_ldp.port, 6514)
          network  = "tcp"
          protocol = "rfc5424"
          tls      = { insecure = false }
        }
      } : {},
    )
    none = {}
  }

  # The kubelet stats pipeline ("metrics") and QoD's own ("metrics/qod").
  metrics_exporters = lookup({
    otlp         = ["otlp_http"]
    cloudwatch   = ["awsemf/kubelet"]
    google_cloud = ["googlemanagedprometheus"]
    none         = []
  }, local.dest, ["prometheus_remote_write"])
  qod_metrics_exporters = local.dest == "cloudwatch" ? ["awsemf/qod"] : local.metrics_exporters
  logs_exporters = lookup({
    in_cluster    = ["otlp_http/logs"]
    otlp          = ["otlp_http"]
    remote_write  = local.rw_loki ? ["otlp_http/logs"] : []
    cloudwatch    = ["awscloudwatchlogs"]
    google_cloud  = ["googlecloud"]
    azure_monitor = ["azure_monitor"]
    ovh           = local.ldp ? ["syslog/ldp"] : ["otlp_http/logs"]
  }, local.dest, [])
  collect_logs = length(local.logs_exporters) > 0

  # Destination processors, placed just before batch in each pipeline.
  metrics_processors = lookup({
    cloudwatch   = ["filter/cloudwatch"]
    google_cloud = ["resource_detection/gcp"]
  }, local.dest, [])
  logs_processors = lookup({
    google_cloud = ["resource_detection/gcp"]
    ovh          = local.ldp ? ["transform/ldp"] : []
  }, local.dest, [])

  extensions = merge(
    { health_check = { endpoint = "$${env:MY_POD_IP}:13133" } },
    local.dest == "remote_write" && local.rw_auth ? {
      "basic_auth/metrics" = { client_auth = { username = try(local.rw.username, ""), password = "$${env:RW_PASSWORD}" } }
    } : {},
    local.dest == "remote_write" && local.rw_loki_auth ? {
      "basic_auth/logs" = { client_auth = { username = try(local.rw.loki_username, ""), password = "$${env:LOKI_PASSWORD}" } }
    } : {},
    # The Workload Identity webhook injects these into pods labelled
    # azure.workload.identity/use=true whose service account names a client id.
    local.dest == "azure_monitor" ? {
      azure_auth = {
        workload_identity = {
          client_id            = "$${env:AZURE_CLIENT_ID}"
          tenant_id            = "$${env:AZURE_TENANT_ID}"
          federated_token_file = "$${env:AZURE_FEDERATED_TOKEN_FILE}"
        }
        scopes = ["https://monitor.azure.com/.default"]
      }
    } : {},
  )

  telemetry_secret_data = merge(
    local.dest == "otlp" ? { for i, n in local.otlp_header_names : "OTLP_HEADER_${i}" => var.telemetry_otlp_headers[n] } : {},
    local.dest == "remote_write" && local.rw_auth ? { RW_PASSWORD = var.telemetry_remote_write_password } : {},
    local.dest == "remote_write" && local.rw_loki_auth ? { LOKI_PASSWORD = var.telemetry_loki_password } : {},
    local.dest == "azure_monitor" ? { APPLICATIONINSIGHTS_CONNECTION_STRING = var.telemetry_app_insights_connection_string } : {},
    local.ldp ? { LDP_TOKEN = var.telemetry_ldp_token } : {},
  )
  # Decided from non-sensitive inputs only.
  telemetry_secret = (
    (local.dest == "otlp" && length(local.otlp_header_names) > 0) ||
    (local.dest == "remote_write" && (local.rw_auth || local.rw_loki_auth)) ||
    local.dest == "azure_monitor" || local.ldp
  )

  # One DaemonSet: each agent tails the QoD pods' logs on its node, reads its
  # kubelet's pod stats, and scrapes the managers scheduled on its node.
  collector_config = {
    extensions = local.extensions
    receivers = merge(
      {
        prometheus = {
          config = {
            scrape_configs = [{
              job_name        = "quack-on-demand"
              scrape_interval = "15s"
              metrics_path    = "/metrics"
              kubernetes_sd_configs = [{
                role       = "pod"
                namespaces = { names = [var.namespace] }
                selectors = [{
                  role  = "pod"
                  label = "app.kubernetes.io/name=quack-on-demand,app.kubernetes.io/instance=qod"
                  field = "spec.nodeName=$${env:K8S_NODE_NAME}"
                }]
              }]
              relabel_configs = [
                { source_labels = ["__meta_kubernetes_pod_container_port_name"], action = "keep", regex = "rest-ui" },
                { source_labels = ["__meta_kubernetes_pod_name"], target_label = "pod" },
              ]
            }]
          }
        }
      },
      local.collect_logs ? { file_log = { include = ["/var/log/pods/${var.namespace}_*/*/*.log"] } } : {},
    )
    processors = merge(
      {
        batch          = {}
        memory_limiter = { check_interval = "5s", limit_percentage = 80, spike_limit_percentage = 25 }
        # kubelet_stats reports every pod on the node; keep the QoD namespace.
        "filter/qod_pods" = {
          error_mode = "ignore"
          metrics    = { metric = ["resource.attributes[\"k8s.namespace.name\"] != \"${var.namespace}\""] }
        }
      },
      local.dest == "cloudwatch" ? {
        "filter/cloudwatch" = {
          error_mode = "ignore"
          metrics    = { metric = ["not IsMatch(name, \"${local.cw_allowed}\")"] }
        }
      } : {},
      # cloud.region, cloud.availability_zone and k8s.cluster.name from the
      # GKE metadata server: GMP's location and cluster, and Cloud Logging's
      # k8s_container resource.
      local.dest == "google_cloud" ? {
        "resource_detection/gcp" = { detectors = ["gcp"], timeout = "10s" }
      } : {},
      # The syslog exporter builds each RFC 5424 message from record
      # attributes; LDP routes it by the stream token in its structured data.
      local.ldp ? {
        "transform/ldp" = {
          error_mode = "ignore"
          log_statements = [{
            context = "log"
            statements = [
              "set(attributes[\"message\"], body)",
              "set(attributes[\"hostname\"], resource.attributes[\"k8s.pod.name\"])",
              "set(attributes[\"appname\"], resource.attributes[\"k8s.container.name\"])",
              "set(attributes[\"structured_data\"], {\"token@29084\": {\"X-OVH-TOKEN\": \"$${env:LDP_TOKEN}\", \"namespace\": resource.attributes[\"k8s.namespace.name\"]}})",
            ]
          }]
        }
      } : {},
    )
    exporters = local.exporters[local.dest]
    service = {
      extensions = keys(local.extensions)
      pipelines = merge(
        # The kubeletMetrics preset adds kubelet_stats to the "metrics" pipeline.
        { metrics = { receivers = [], processors = concat(["memory_limiter", "filter/qod_pods"], local.metrics_processors, ["batch"]), exporters = local.metrics_exporters } },
        { "metrics/qod" = { receivers = ["prometheus"], processors = concat(["memory_limiter"], local.metrics_processors, ["batch"]), exporters = local.qod_metrics_exporters } },
        # The logsCollection preset adds file_log to the "logs" pipeline.
        local.collect_logs ? { logs = { receivers = [], processors = concat(["memory_limiter"], local.logs_processors, ["batch"]), exporters = local.logs_exporters } } : {},
      )
    }
  }

  collector_values = {
    mode  = "daemonset"
    image = { repository = "otel/opentelemetry-collector-contrib", tag = local.collector_image_tag }
    presets = {
      logsCollection       = { enabled = local.collect_logs }
      kubernetesAttributes = { enabled = true }
      kubeletMetrics       = { enabled = true }
    }
    clusterRole = {
      create = true
      rules  = [{ apiGroups = [""], resources = ["pods"], verbs = ["get", "list", "watch"] }]
    }
    # Cloud destinations sign with this service account's identity.
    serviceAccount = {
      create = true
      annotations = merge(
        var.telemetry_service_account_annotations,
        local.dest == "azure_monitor" ? { "azure.workload.identity/client-id" = try(local.am.client_id, "") } : {},
      )
    }
    podLabels = merge(
      var.telemetry_pod_labels,
      local.dest == "azure_monitor" ? { "azure.workload.identity/use" = "true" } : {},
    )
    alternateConfig = local.collector_config
    extraEnvsFrom   = local.telemetry_secret ? [{ secretRef = { name = "qod-telemetry-auth" } }] : []
    # Query pods may run on tainted nodes; their logs must still be collected.
    tolerations = [{ operator = "Exists" }]
    resources   = { requests = { cpu = "100m", memory = "256Mi" }, limits = { memory = "512Mi" } }
    ports = {
      otlp             = { enabled = false }
      "otlp-http"      = { enabled = false }
      "jaeger-compact" = { enabled = false }
      "jaeger-thrift"  = { enabled = false }
      "jaeger-grpc"    = { enabled = false }
      zipkin           = { enabled = false }
    }
  }
  storage_class_value = var.storage_class != "" ? { storageClass = var.storage_class } : {}

  prometheus_values = {
    server = {
      extraFlags       = ["web.enable-lifecycle", "web.enable-remote-write-receiver"]
      retention        = var.metrics_retention
      persistentVolume = merge({ enabled = true, size = var.prometheus_volume_size }, local.storage_class_value)
    }
    # Fed by the collector's remote_write; it scrapes nothing itself.
    scrapeConfigs = { for j in [
      "prometheus", "kubernetes-api-servers", "kubernetes-nodes", "kubernetes-nodes-cadvisor",
      "kubernetes-service-endpoints", "kubernetes-service-endpoints-slow", "prometheus-pushgateway",
      "kubernetes-services", "kubernetes-pods", "kubernetes-pods-slow",
    ] : j => { enabled = false } }
    # No scraping, so no Kubernetes API access: enable rbac before adding any scrape job.
    rbac                       = { create = false }
    alertmanager               = { enabled = false }
    "kube-state-metrics"       = { enabled = false }
    "prometheus-node-exporter" = { enabled = false }
    "prometheus-pushgateway"   = { enabled = false }
  }

  loki_values = {
    deploymentMode = "SingleBinary"
    loki = {
      auth_enabled = false
      commonConfig = { replication_factor = 1 }
      storage      = { type = "filesystem" }
      schemaConfig = {
        configs = [{
          from         = "2024-01-01"
          store        = "tsdb"
          object_store = "filesystem"
          schema       = "v13"
          index        = { prefix = "loki_index_", period = "24h" }
        }]
      }
      limits_config = { retention_period = var.logs_retention, allow_structured_metadata = true }
      compactor     = { retention_enabled = true, delete_request_store = "filesystem" }
    }
    singleBinary = { replicas = 1, persistence = merge({ enabled = true, size = var.loki_volume_size }, local.storage_class_value) }
    backend      = { replicas = 0 }
    read         = { replicas = 0 }
    write        = { replicas = 0 }
    chunksCache  = { enabled = false }
    resultsCache = { enabled = false }
    gateway      = { enabled = false }
    lokiCanary   = { enabled = false }
    test         = { enabled = false }
    minio        = { enabled = false }
  }

  grafana_values = {
    admin         = { existingSecret = "qod-grafana-admin", userKey = "admin-user", passwordKey = "admin-password" }
    testFramework = { enabled = false }
    datasources = {
      "datasources.yaml" = {
        apiVersion = 1
        datasources = concat(
          [{ name = "Prometheus", uid = "prometheus-local", type = "prometheus", access = "proxy", url = "http://qod-prometheus-server", isDefault = true, editable = false }],
          local.loki_here ? [{ name = "Loki", uid = "loki-local", type = "loki", access = "proxy", url = "http://qod-loki:3100", editable = false }] : [],
        )
      }
    }
    dashboardProviders = {
      "dashboardproviders.yaml" = {
        apiVersion = 1
        providers = [{
          name    = "qod", orgId = 1, folder = "QoD", type = "file", disableDeletion = true, editable = false
          options = { path = "/var/lib/grafana/dashboards/qod" }
        }]
      }
    }
    dashboardsConfigMaps = { qod = "qod-grafana-dashboards" }
  }
}

resource "kubernetes_namespace_v1" "telemetry" {
  count = local.telemetry_enabled ? 1 : 0

  metadata {
    name = local.tns
    # The log agent mounts /var/log/pods (hostPath), which baseline forbids.
    labels = { "pod-security.kubernetes.io/enforce" = "privileged" }
  }
}

resource "kubernetes_secret_v1" "telemetry_auth" {
  count = local.telemetry_secret ? 1 : 0

  metadata {
    name      = "qod-telemetry-auth"
    namespace = kubernetes_namespace_v1.telemetry[0].metadata[0].name
  }
  data = local.telemetry_secret_data
}

resource "helm_release" "prometheus" {
  count = local.prometheus_here ? 1 : 0

  name       = "qod-prometheus"
  namespace  = kubernetes_namespace_v1.telemetry[0].metadata[0].name
  repository = "https://prometheus-community.github.io/helm-charts"
  chart      = "prometheus"
  version    = local.telemetry_charts.prometheus
  values     = [yamlencode(local.prometheus_values)]
}

resource "helm_release" "loki" {
  count = local.loki_here ? 1 : 0

  name       = "qod-loki"
  namespace  = kubernetes_namespace_v1.telemetry[0].metadata[0].name
  repository = "https://grafana.github.io/helm-charts"
  chart      = "loki"
  version    = local.telemetry_charts.loki
  values     = [yamlencode(local.loki_values)]
}

resource "random_password" "grafana" {
  count   = local.prometheus_here ? 1 : 0
  length  = 24
  special = false
}

resource "kubernetes_secret_v1" "grafana_admin" {
  count = local.prometheus_here ? 1 : 0

  metadata {
    name      = "qod-grafana-admin"
    namespace = kubernetes_namespace_v1.telemetry[0].metadata[0].name
  }
  data = {
    "admin-user"     = "admin"
    "admin-password" = random_password.grafana[0].result
  }
}

resource "kubernetes_config_map_v1" "dashboards" {
  count = local.prometheus_here ? 1 : 0

  metadata {
    name      = "qod-grafana-dashboards"
    namespace = kubernetes_namespace_v1.telemetry[0].metadata[0].name
  }
  data = { "qod-kubernetes.json" = file("${path.module}/dashboards/qod-kubernetes.json") }
}

resource "helm_release" "grafana" {
  count = local.prometheus_here ? 1 : 0

  name       = "qod-grafana"
  namespace  = kubernetes_namespace_v1.telemetry[0].metadata[0].name
  repository = "https://grafana.github.io/helm-charts"
  chart      = "grafana"
  version    = local.telemetry_charts.grafana
  values     = [yamlencode(local.grafana_values)]

  depends_on = [kubernetes_secret_v1.grafana_admin, kubernetes_config_map_v1.dashboards]
}

resource "helm_release" "otel" {
  count = local.telemetry_enabled ? 1 : 0

  name       = "qod-otel"
  namespace  = kubernetes_namespace_v1.telemetry[0].metadata[0].name
  repository = "https://open-telemetry.github.io/opentelemetry-helm-charts"
  chart      = "opentelemetry-collector"
  version    = local.telemetry_charts.otel
  values     = [yamlencode(local.collector_values)]

  depends_on = [kubernetes_secret_v1.telemetry_auth, helm_release.prometheus, helm_release.loki]
}

# --- Telemetry NetworkPolicies --------------------------------------------------
# Prometheus takes remote writes and lifecycle calls, Loki runs without auth:
# without these, any pod of the cluster could write, delete or read either.
# The telemetry namespace admits nothing by default; the collector and Grafana
# reach Prometheus and Loki on their API ports only. Kubelet probes and
# kubectl port-forward are not subject to NetworkPolicy.

locals {
  # Pod labels of the four charts, read from their rendered manifests.
  collector_pod_labels  = { "app.kubernetes.io/name" = "opentelemetry-collector", "app.kubernetes.io/instance" = "qod-otel" }
  grafana_pod_labels    = { "app.kubernetes.io/name" = "grafana", "app.kubernetes.io/instance" = "qod-grafana" }
  prometheus_pod_labels = { "app.kubernetes.io/name" = "prometheus", "app.kubernetes.io/instance" = "qod-prometheus", "app.kubernetes.io/component" = "server" }
  loki_pod_labels       = { "app.kubernetes.io/name" = "loki", "app.kubernetes.io/instance" = "qod-loki" }
  telemetry_readers     = [local.collector_pod_labels, local.grafana_pod_labels]
}

resource "kubernetes_network_policy_v1" "telemetry_default_deny" {
  count = local.telemetry_enabled ? 1 : 0

  metadata {
    name      = "qod-telemetry-default-deny"
    namespace = kubernetes_namespace_v1.telemetry[0].metadata[0].name
  }

  spec {
    pod_selector {}
    policy_types = ["Ingress"]
  }
}

resource "kubernetes_network_policy_v1" "prometheus_ingress" {
  count = local.prometheus_here ? 1 : 0

  metadata {
    name      = "qod-prometheus-ingress"
    namespace = kubernetes_namespace_v1.telemetry[0].metadata[0].name
  }

  spec {
    pod_selector {
      match_labels = local.prometheus_pod_labels
    }
    policy_types = ["Ingress"]

    # The collector writes, Grafana reads. Prometheus scrapes nothing, not even
    # itself, and its config reloader calls it on 127.0.0.1.
    ingress {
      ports {
        port     = "9090"
        protocol = "TCP"
      }
      dynamic "from" {
        for_each = local.telemetry_readers
        content {
          pod_selector {
            match_labels = from.value
          }
        }
      }
    }
  }
}

resource "kubernetes_network_policy_v1" "loki_ingress" {
  count = local.loki_here ? 1 : 0

  metadata {
    name      = "qod-loki-ingress"
    namespace = kubernetes_namespace_v1.telemetry[0].metadata[0].name
  }

  spec {
    pod_selector {
      match_labels = local.loki_pod_labels
    }
    policy_types = ["Ingress"]

    # The collector pushes logs over OTLP/HTTP, Grafana queries.
    ingress {
      ports {
        port     = "3100"
        protocol = "TCP"
      }
      dynamic "from" {
        for_each = local.telemetry_readers
        content {
          pod_selector {
            match_labels = from.value
          }
        }
      }
    }

    # SingleBinary Loki joins its own memberlist ring (7946) and calls its
    # compactor over gRPC (9095) through Services, so it reaches itself by
    # pod IP.
    ingress {
      ports {
        port     = "7946"
        protocol = "TCP"
      }
      ports {
        port     = "9095"
        protocol = "TCP"
      }
      ports {
        port     = "3100"
        protocol = "TCP"
      }
      from {
        pod_selector {
          match_labels = local.loki_pod_labels
        }
      }
    }
  }
}
