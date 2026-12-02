locals {
  # Peers the chart's manager policy admits on 20900, 31338 and 9494. Never
  # empty: the chart reads an empty list as "everyone". Outside traffic is
  # admitted per port by the policies in exposure.tf.
  in_cluster_peers = concat(
    # Any pod in any namespace that carries this label is a trusted in-cluster client.
    [{
      namespaceSelector = {}
      podSelector       = { matchLabels = { (local.client_label) = "true" } }
    }],
    local.telemetry_enabled ? [{
      namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = local.telemetry_namespace } }
      podSelector       = { matchLabels = { "app.kubernetes.io/name" = "opentelemetry-collector" } }
    }] : [],
  )

  # extra_egress in the chart's raw NetworkPolicy shape, appended to the
  # query pod policy (networkPolicy.extraEgress). Never an empty "to": see
  # local.extra_egress.
  extra_egress_raw = [for r in local.extra_egress : {
    to = concat(
      [for c in r.cidrs : { ipBlock = merge({ cidr = c }, length(local.imds_except[c]) > 0 ? { except = local.imds_except[c] } : {}) }],
      r.any_pod ? [{ namespaceSelector = {} }] : [],
      length(r.namespace_labels) + length(r.pod_labels) > 0 ? [merge(
        length(r.namespace_labels) > 0 ? { namespaceSelector = { matchLabels = r.namespace_labels } } : {},
        length(r.pod_labels) > 0 ? { podSelector = { matchLabels = r.pod_labels } } : {},
      )] : [],
    )
    ports = [{ protocol = "TCP", port = r.port }]
  }]

  qod_values = {
    replicaCount = var.manager_replicas

    # The managers read the qod-tls Secret at start only: a new certificate
    # changes this annotation, which rolls them. The certificate is public;
    # never put a password, or a hash of one, in Helm values.
    podAnnotations = { "checksum/tls" = nonsensitive(sha256(local.tls_cert_pem)) }

    serviceAccount = {
      create      = true
      annotations = var.service_account_annotations
    }

    postgres = {
      host              = var.postgres.host
      port              = var.postgres.port
      user              = var.postgres.user
      dbName            = var.postgres.database
      password          = ""
      existingSecret    = local.secret_names.postgres
      existingSecretKey = "password"
    }

    storage = { dataPath = var.data_path }

    s3 = merge(
      {
        endpoint  = var.s3.endpoint
        region    = var.s3.region
        urlStyle  = var.s3.url_style
        useSsl    = var.s3.use_ssl
        accessKey = ""
        secretKey = ""
      },
      local.s3_keys ? {
        existingSecret             = local.secret_names.s3
        existingSecretAccessKeyKey = "accessKey"
        existingSecretSecretKeyKey = "secretKey"
      } : {},
    )

    admin = {
      username          = var.admin_username
      password          = ""
      existingSecret    = local.secret_names.admin
      existingSecretKey = "password"
    }

    # Remote DuckDB clients require TLS on the Quack front door.
    quack = { enabled = true, tls = { enabled = true } }

    flightsql = {
      tls = {
        enabled        = true
        existingSecret = local.secret_names.tls
        certKey        = "tls.crt"
        keyKey         = "tls.key"
      }
    }

    networkPolicy = {
      enabled     = true
      ingressFrom = local.in_cluster_peers
      postgres    = { port = var.postgres.port }
      extraEgress = local.extra_egress_raw
      # The chart opens 21900-22500 between managers and query pods, but its
      # Kubernetes backend starts query pods on 8080 (QOD_K8S_QUACK_PORT
      # default), so the manager could never reach them.
      nodePortRange = { from = local.query_pod_port, to = local.query_pod_port }
    }

    metrics = { sink = "prometheus" }
  }
}

resource "helm_release" "qod" {
  name       = local.release
  namespace  = local.ns
  repository = var.chart_repository
  chart      = "quack-on-demand"
  version    = var.qod_version
  values     = [yamlencode(local.qod_values)]

  # Managers stay unready until PostgreSQL answers; a fresh bundled database
  # can take a few minutes.
  wait    = true
  timeout = 900

  depends_on = [
    kubernetes_secret_v1.admin,
    kubernetes_secret_v1.postgres,
    kubernetes_secret_v1.s3,
    kubernetes_secret_v1.tls,
    kubernetes_limit_range_v1.query_defaults,
    kubernetes_network_policy_v1.manager_egress,
  ]
}
