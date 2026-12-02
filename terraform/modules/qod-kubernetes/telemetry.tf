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

  dest       = var.telemetry_destination
  in_cluster = local.dest == "in_cluster"
  tns        = local.telemetry_namespace

  prometheus_url = "http://qod-prometheus-server.${local.tns}.svc"
  loki_url       = "http://qod-loki.${local.tns}.svc:3100"

  otlp_header_names = nonsensitive(sort(keys(var.telemetry_otlp_headers)))
  rw                = var.telemetry_remote_write
  rw_auth           = try(local.rw.username, "") != ""
  rw_loki           = try(local.rw.loki_url, "") != ""
  rw_loki_auth      = try(local.rw.loki_username, "") != ""

  exporters = {
    in_cluster = {
      prometheus_remote_write = {
        endpoint                         = "${local.prometheus_url}/api/v1/write"
        resource_to_telemetry_conversion = { enabled = true }
      }
      "otlp_http/logs" = { logs_endpoint = "${local.loki_url}/otlp/v1/logs" }
    }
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
    none = {}
  }

  metrics_exporters = local.dest == "otlp" ? ["otlp_http"] : ["prometheus_remote_write"]
  logs_exporters    = local.dest == "otlp" ? ["otlp_http"] : (local.in_cluster || local.rw_loki ? ["otlp_http/logs"] : [])
  collect_logs      = length(local.logs_exporters) > 0

  extensions = merge(
    { health_check = { endpoint = "$${env:MY_POD_IP}:13133" } },
    local.dest == "remote_write" && local.rw_auth ? {
      "basic_auth/metrics" = { client_auth = { username = try(local.rw.username, ""), password = "$${env:RW_PASSWORD}" } }
    } : {},
    local.dest == "remote_write" && local.rw_loki_auth ? {
      "basic_auth/logs" = { client_auth = { username = try(local.rw.loki_username, ""), password = "$${env:LOKI_PASSWORD}" } }
    } : {},
  )

  telemetry_secret_data = merge(
    local.dest == "otlp" ? { for i, n in local.otlp_header_names : "OTLP_HEADER_${i}" => var.telemetry_otlp_headers[n] } : {},
    local.dest == "remote_write" && local.rw_auth ? { RW_PASSWORD = var.telemetry_remote_write_password } : {},
    local.dest == "remote_write" && local.rw_loki_auth ? { LOKI_PASSWORD = var.telemetry_loki_password } : {},
  )
  # Decided from non-sensitive inputs only.
  telemetry_secret = (
    (local.dest == "otlp" && length(local.otlp_header_names) > 0) ||
    (local.dest == "remote_write" && (local.rw_auth || local.rw_loki_auth))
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
    processors = {
      batch          = {}
      memory_limiter = { check_interval = "5s", limit_percentage = 80, spike_limit_percentage = 25 }
      # kubelet_stats reports every pod on the node; keep the QoD namespace.
      "filter/qod_pods" = {
        error_mode = "ignore"
        metrics    = { metric = ["resource.attributes[\"k8s.namespace.name\"] != \"${var.namespace}\""] }
      }
    }
    exporters = local.exporters[local.dest]
    service = {
      extensions = keys(local.extensions)
      pipelines = merge(
        # The kubeletMetrics preset adds kubelet_stats to the "metrics" pipeline.
        { metrics = { receivers = [], processors = ["memory_limiter", "filter/qod_pods", "batch"], exporters = local.metrics_exporters } },
        { "metrics/qod" = { receivers = ["prometheus"], processors = ["memory_limiter", "batch"], exporters = local.metrics_exporters } },
        # The logsCollection preset adds file_log to the "logs" pipeline.
        local.collect_logs ? { logs = { receivers = [], processors = ["memory_limiter", "batch"], exporters = local.logs_exporters } } : {},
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
    serviceAccount  = { create = true, annotations = var.telemetry_service_account_annotations }
    podLabels       = var.telemetry_pod_labels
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
        datasources = [
          { name = "Prometheus", uid = "prometheus-local", type = "prometheus", access = "proxy", url = "http://qod-prometheus-server", isDefault = true, editable = false },
          { name = "Loki", uid = "loki-local", type = "loki", access = "proxy", url = "http://qod-loki:3100", editable = false },
        ]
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
  count = local.in_cluster ? 1 : 0

  name       = "qod-prometheus"
  namespace  = kubernetes_namespace_v1.telemetry[0].metadata[0].name
  repository = "https://prometheus-community.github.io/helm-charts"
  chart      = "prometheus"
  version    = local.telemetry_charts.prometheus
  values     = [yamlencode(local.prometheus_values)]
}

resource "helm_release" "loki" {
  count = local.in_cluster ? 1 : 0

  name       = "qod-loki"
  namespace  = kubernetes_namespace_v1.telemetry[0].metadata[0].name
  repository = "https://grafana.github.io/helm-charts"
  chart      = "loki"
  version    = local.telemetry_charts.loki
  values     = [yamlencode(local.loki_values)]
}

resource "random_password" "grafana" {
  count   = local.in_cluster ? 1 : 0
  length  = 24
  special = false
}

resource "kubernetes_secret_v1" "grafana_admin" {
  count = local.in_cluster ? 1 : 0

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
  count = local.in_cluster ? 1 : 0

  metadata {
    name      = "qod-grafana-dashboards"
    namespace = kubernetes_namespace_v1.telemetry[0].metadata[0].name
  }
  data = { "qod-kubernetes.json" = file("${path.module}/dashboards/qod-kubernetes.json") }
}

resource "helm_release" "grafana" {
  count = local.in_cluster ? 1 : 0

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
  count = local.in_cluster ? 1 : 0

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
  count = local.in_cluster ? 1 : 0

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
