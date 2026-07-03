resource "kubernetes_namespace" "this" {
  metadata {
    name = var.namespace
  }
}

locals {
  ns = kubernetes_namespace.this.metadata[0].name
}

resource "kubernetes_secret" "pg" {
  metadata {
    name      = "qod-pg"
    namespace = local.ns
  }
  data = { pgPassword = var.pg_password }
}

resource "kubernetes_secret" "s3" {
  metadata {
    name      = "qod-s3"
    namespace = local.ns
  }
  data = {
    s3AccessKey = var.s3_access_key_id
    s3SecretKey = var.s3_secret_access_key
  }
}

resource "kubernetes_secret" "admin" {
  metadata {
    name      = "qod-admin"
    namespace = local.ns
  }
  data = { adminPassword = var.admin_password }
}

resource "kubernetes_secret" "apikey" {
  metadata {
    name      = "qod-apikey"
    namespace = local.ns
  }
  data = { apiKey = var.api_key }
}

# The manager spawns Quack node pods with NO resource requests. Without a
# default, the scheduler would stack all of them on one node and OOM it.
# This LimitRange injects a default request so the pods reserve capacity and
# spread across the node group. default_request only (no default limit) so
# the node pods are not throttled.
resource "kubernetes_limit_range" "node_defaults" {
  metadata {
    name      = "qod-node-defaults"
    namespace = local.ns
  }
  spec {
    limit {
      type = "Container"
      default_request = {
        cpu    = var.node_default_cpu
        memory = var.node_default_memory
      }
    }
  }
}

resource "helm_release" "this" {
  name      = var.release_name
  namespace = local.ns
  chart     = var.chart_path

  values = [yamlencode({
    replicaCount = 1
    image = {
      repository = var.manager_image_repository
      tag        = var.manager_image_tag
    }
    quackNode = {
      image = var.node_image
    }
    serviceAccount = {
      create = true
      name   = var.service_account_name
      # IRSA: annotate the manager SA so its pods assume the CloudWatch role.
      # Empty role arn => no annotation (default credential chain / no push).
      annotations = var.service_account_role_arn != "" ? {
        "eks.amazonaws.com/role-arn" = var.service_account_role_arn
      } : {}
    }
    rbac = { create = true }
    service = {
      rest = {
        type        = "LoadBalancer"
        port        = 20900
        annotations = var.nlb_annotations
      }
      flightsql = {
        type        = "LoadBalancer"
        port        = 31338
        annotations = var.nlb_annotations
      }
    }
    postgres = {
      host              = var.pg_host
      port              = var.pg_port
      user              = var.pg_user
      dbName            = var.pg_dbname
      schema            = "main"
      existingSecret    = kubernetes_secret.pg.metadata[0].name
      existingSecretKey = "pgPassword"
    }
    storage = {
      dataPath = "s3://${var.s3_bucket}/qod"
    }
    s3 = {
      endpoint                   = "https://s3.${var.s3_region}.amazonaws.com"
      region                     = var.s3_region
      urlStyle                   = "vhost"
      useSsl                     = true
      existingSecret             = kubernetes_secret.s3.metadata[0].name
      existingSecretAccessKeyKey = "s3AccessKey"
      existingSecretSecretKeyKey = "s3SecretKey"
    }
    admin = {
      username          = var.admin_username
      existingSecret    = kubernetes_secret.admin.metadata[0].name
      existingSecretKey = "adminPassword"
    }
    apiKey = {
      existingSecret    = kubernetes_secret.apikey.metadata[0].name
      existingSecretKey = "apiKey"
    }
    flightsql = {
      tls = merge(
        { enabled = true },
        # Opt-in CA-signed cert. Empty existingSecret => self-signed (the
        # chart auto-generates one at boot). certKey/keyKey are only meaningful
        # alongside an existingSecret, so they ride in the same conditional.
        var.flightsql_tls_existing_secret != "" ? {
          existingSecret = var.flightsql_tls_existing_secret
          certKey        = var.flightsql_tls_cert_key
          keyKey         = var.flightsql_tls_key_key
        } : {}
      )
    }
    metrics = { sink = var.metrics_sink }

    # CloudWatch tuning is passed through the chart's generic env map (the
    # configmap only wires QOD_METRICS_SINK directly). Only inject when the
    # aws sink is active so other sinks stay clean.
    env = var.metrics_sink == "aws" ? {
      QOD_METRICS_AWS_NAMESPACE = var.metrics_aws_namespace
      QOD_METRICS_AWS_STEP_SEC  = tostring(var.metrics_aws_step_sec)
    } : {}
  })]

  depends_on = [
    kubernetes_secret.pg,
    kubernetes_secret.s3,
    kubernetes_secret.admin,
    kubernetes_secret.apikey,
    kubernetes_limit_range.node_defaults,
  ]
}
