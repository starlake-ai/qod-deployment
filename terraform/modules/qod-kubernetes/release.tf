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
  extra_egress_raw = [for i, r in local.extra_egress : {
    to = concat(
      [for j, c in r.cidrs : { ipBlock = merge({ cidr = c }, length(local.extra_egress_except[i][j]) > 0 ? { except = local.extra_egress_except[i][j] } : {}) }],
      r.any_pod ? [{ namespaceSelector = {} }] : [],
      length(r.namespace_labels) + length(r.pod_labels) > 0 ? [merge(
        length(r.namespace_labels) > 0 ? { namespaceSelector = { matchLabels = r.namespace_labels } } : {},
        length(r.pod_labels) > 0 ? { podSelector = { matchLabels = r.pod_labels } } : {},
      )] : [],
    )
    ports = [{ protocol = "TCP", port = r.port }]
  }]

  # Without keys the chart renders no QOD_S3_* at all (qod.s3Enabled needs
  # them), so the endpoint, region, URL style and TLS flag go in as manager
  # env. The manager forwards QOD_S3_* to every query pod it spawns
  # (NodeSecretFiles.CloudSettingKeys), and the pod's credential chain signs.
  s3_keyless_env = var.s3 != null && !local.s3_keys ? {
    QOD_S3_ENDPOINT  = var.s3.endpoint
    QOD_S3_REGION    = var.s3.region
    QOD_S3_URL_STYLE = var.s3.url_style
    QOD_S3_USE_SSL   = var.s3.use_ssl ? "true" : "false"
  } : {}
  # Manager env (the chart's env, which wins over its ConfigMap).
  qod_env = merge(var.manager_env, local.s3_keyless_env)

  # Every variable chart 0.16.1 sets on the manager container (configmap.yaml
  # and deployment.yaml's env, and the names validateValues refuses), all
  # driven through the chart's values: manager_env may not replace one, since
  # the chart's env wins over its ConfigMap. JAVA_OPTS stays free: the chart
  # lets env replace javaOpts.
  chart_env_names = [
    "PROXY_TLS_CERT_CHAIN", "PROXY_TLS_ENABLED", "PROXY_TLS_PRIVATE_KEY",
    "QOD_ADMIN_PASSWORD", "QOD_ADMIN_USERNAME",
    "QOD_AUTH_KEYCLOAK_BASE_URL", "QOD_AUTH_KEYCLOAK_CLIENT_ID", "QOD_AUTH_KEYCLOAK_CLIENT_SECRET",
    "QOD_AUTH_KEYCLOAK_ENABLED", "QOD_AUTH_KEYCLOAK_ISSUER", "QOD_AUTH_KEYCLOAK_REALM",
    "QOD_AZURE_ACCOUNT_NAME", "QOD_AZURE_CREDENTIAL_CHAIN",
    "QOD_BOOTSTRAP_YAML", "QOD_DATA_EDGE_ENABLED", "QOD_DRAIN_TIMEOUT_SEC", "QOD_DUCKLAKE_DATA_PATH",
    "QOD_HA_ENABLED", "QOD_INTERNAL_PORT", "QOD_INTERNAL_URL",
    "QOD_K8S_AZURE_WORKLOAD_IDENTITY", "QOD_K8S_IMAGE", "QOD_K8S_NAMESPACE", "QOD_K8S_SERVICE_ACCOUNT",
    "QOD_METRICS_SINK", "QOD_MGMT_IDENTITY_SOURCE", "QOD_MGMT_OIDC_CLIENT_ID", "QOD_MGMT_OIDC_CLIENT_SECRET",
    "QOD_MGMT_OIDC_ISSUER_URL", "QOD_MGMT_OIDC_SCOPES", "QOD_MGMT_PUBLIC_BASE_URL",
    "QOD_PG_DBNAME", "QOD_PG_HOST", "QOD_PG_PASSWORD", "QOD_PG_PORT", "QOD_PG_SCHEMA", "QOD_PG_USER",
    "QOD_POD_IP", "QOD_POOL_DRAIN_TIMEOUT_SEC",
    "QOD_QUACK_ENABLED", "QOD_QUACK_TLS_CERT_CHAIN", "QOD_QUACK_TLS_ENABLED", "QOD_QUACK_TLS_PRIVATE_KEY",
    "QOD_RUNTIME_TYPE",
    "QOD_S3_ACCESS_KEY_ID", "QOD_S3_ENDPOINT", "QOD_S3_REGION", "QOD_S3_SECRET_ACCESS_KEY",
    "QOD_S3_URL_STYLE", "QOD_S3_USE_SSL",
    "QOD_SESSION_JWT_SECRET",
  ]

  # QoD settings the chart leaves at QoD's defaults but the module relies on:
  # the query pods' NetworkPolicies admit 8080 only (QOD_K8S_QUACK_PORT), the
  # chart's node policy selects managed-by: quack-on-demand (QOD_K8S_POD_LABEL),
  # and Pod Security admits the query pods' security context
  # (QOD_K8S_RUN_AS_USER). The manager applies these to the pods it starts, so
  # manager_env may not change them either.
  #
  # Also refused, for the same reason:
  #  - isolation: a Service type that exposes query pods, and raw pod templates;
  #  - store credentials and settings that s3 and azure own;
  #  - the ports and binds the module relies on;
  #  - the embedded metastore, which bypasses the postgres input;
  #  - QOD_CONFIG_FILE, which bypasses this whole list.
  module_env_names = [
    "QOD_K8S_POD_LABEL", "QOD_K8S_QUACK_PORT", "QOD_K8S_RUN_AS_USER",
    "QOD_K8S_SERVICE_TYPE", "QOD_POD_TEMPLATE_ENABLED",
    "QOD_AZURE_CONNECTION_STRING", "QOD_GCS_KEY_ID", "QOD_GCS_SECRET",
    "PROXY_PORT", "PROXY_HOST", "QOD_QUACK_PORT", "QOD_QUACK_HOST",
    "QOD_ON_DEMAND_PORT", "QOD_ON_DEMAND_HOST",
    "QOD_PG_EMBEDDED", "QOD_PG_EMBEDDED_PORT", "QOD_PG_EMBEDDED_DATA_DIR",
    "QOD_CONFIG_FILE",
  ]

  # manager_env is "Not for secrets": names that look like one are refused.
  # Case-insensitive. QOD_FEDERATION_SECRET_STORE matches by accident; no
  # setting the module or the stacks use does.
  secret_env_pattern = "(?i)(PASSWORD|SECRET|TOKEN|PRIVATE|API_?KEY|ACCESS_KEY|CONNECTION_STRING|JWT)"

  # Indexed, not a conditional: a conditional would unify both shapes into a
  # map of strings and turn useSsl into "true". Without s3, only the chart's
  # inline demo keys are overridden.
  s3_values = {
    none = { accessKey = "", secretKey = "" }
    s3 = merge(
      {
        endpoint  = try(var.s3.endpoint, "")
        region    = try(var.s3.region, "")
        urlStyle  = try(var.s3.url_style, "")
        useSsl    = try(var.s3.use_ssl, true)
        accessKey = ""
        secretKey = ""
      },
      local.s3_keys ? {
        existingSecret             = local.secret_names.s3
        existingSecretAccessKeyKey = "accessKey"
        existingSecretSecretKeyKey = "secretKey"
      } : {},
    )
  }[var.s3 == null ? "none" : "s3"]

  qod_base_values = {
    replicaCount = var.manager_replicas

    # The managers read the qod-tls Secret at start only: a new certificate
    # changes this annotation, which rolls them. The certificate is public;
    # never put a password, or a hash of one, in Helm values.
    podAnnotations = { "checksum/tls" = nonsensitive(sha256(local.tls_cert_pem)) }

    # The query pods run under this service account too (QOD_K8S_SERVICE_ACCOUNT),
    # so a pod identity bound to it reaches them.
    serviceAccount = {
      create = true
      annotations = merge(
        var.service_account_annotations,
        var.azure != null ? { "azure.workload.identity/client-id" = var.azure.client_id } : {},
      )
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

    s3 = local.s3_values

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

    networkPolicy = merge(
      {
        enabled     = true
        ingressFrom = local.in_cluster_peers
        # The chart takes one CIDR, the single ipBlock of the managers' and
        # query pods' PostgreSQL rule; without it the port opens to every address.
        postgres    = merge({ port = var.postgres.port }, var.postgres.cidr != "" ? { cidr = var.postgres.cidr } : {})
        extraEgress = local.extra_egress_raw
      },
      # Charts before 0.16.2 only: they open 21900-22500 between managers and
      # query pods, but the Kubernetes backend starts query pods on 8080
      # (QOD_K8S_QUACK_PORT default), so the manager could never reach them.
      # Later charts open that port themselves and refuse the value.
      local.chart_takes_port_range ? { nodePortRange = { from = local.query_pod_port, to = local.query_pod_port } } : {},
      # The query pods' 443 rule; the managers read no data file.
      length(var.object_store_cidrs) > 0 ? { objectStore = { cidrs = var.object_store_cidrs } } : {},
    )

    metrics = { sink = "prometheus" }
  }

  qod_values = merge(
    local.qod_base_values,
    # The managers sign nothing; each query pod whose database uses the data
    # path gets the azure.workload.identity/use label from the manager
    # (QOD_K8S_AZURE_WORKLOAD_IDENTITY), and the webhook mounts its token.
    var.azure != null ? {
      azure = {
        accountName      = var.azure.account_name
        credentialChain  = "workload_identity"
        workloadIdentity = { enabled = true }
      }
    } : {},
    length(local.qod_env) > 0 ? { env = local.qod_env } : {},
  )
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
