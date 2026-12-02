locals {
  pg_cluster = "qod-pg-cluster" # the cluster chart's name for release "qod-pg"

  postgres = local.bundled_pg ? {
    host     = "${local.pg_cluster}-rw.${var.data_namespace}.svc"
    port     = 5432
    user     = "qod"
    database = "qod"
  } : var.external_postgres

  postgres_password = local.bundled_pg ? random_password.postgres[0].result : var.external_postgres_password

  # A query pod runs CREATE DATABASE and ATTACH the moment it starts, once.
  # k3s's policy controller adds a new pod to the namespace peer about a
  # second later and rejects it until then, which leaves the node without its
  # catalog for good. An ipBlock peer has no such delay.
  postgres_pod_cidrs = var.postgres_pod_cidrs != null ? var.postgres_pod_cidrs : local.d.pod_cidrs
}

resource "helm_release" "cnpg_operator" {
  count = local.bundled_pg ? 1 : 0

  name             = "cnpg"
  namespace        = "cnpg-system"
  create_namespace = true
  repository       = "https://cloudnative-pg.github.io/charts"
  chart            = "cloudnative-pg"
  version          = "0.29.2"
  wait             = true

  depends_on = [terraform_data.inputs]
}

resource "random_password" "postgres" {
  count   = local.bundled_pg ? 1 : 0
  length  = 32
  special = false
}

resource "kubernetes_secret_v1" "postgres_owner" {
  count = local.bundled_pg ? 1 : 0

  metadata {
    name      = "qod-postgres-owner"
    namespace = kubernetes_namespace_v1.data[0].metadata[0].name
  }
  type = "kubernetes.io/basic-auth"
  data = {
    username = "qod"
    password = random_password.postgres[0].result
  }
}

# The Cluster resource goes through CloudNativePG's own chart: a raw
# kubernetes_manifest would fail to plan before the operator's CRDs exist.
resource "helm_release" "postgres" {
  count = local.bundled_pg ? 1 : 0

  name       = "qod-pg"
  namespace  = kubernetes_namespace_v1.data[0].metadata[0].name
  repository = "https://cloudnative-pg.github.io/charts"
  chart      = "cluster"
  version    = "0.9.0"
  wait       = true

  values = [yamlencode({
    type    = "postgresql"
    mode    = "standalone"
    version = { postgresql = "16" }
    cluster = {
      instances             = local.postgres_instances
      storage               = { size = var.postgres_volume_size, storageClass = local.storage_class }
      enableSuperuserAccess = false
      initdb = {
        database = "qod"
        owner    = "qod"
        secret   = { name = kubernetes_secret_v1.postgres_owner[0].metadata[0].name }
      }
      # QoD creates one database per tenant: its role needs CREATEDB, not superuser.
      roles = [{
        name           = "qod"
        ensure         = "present"
        login          = true
        createdb       = true
        superuser      = false
        passwordSecret = { name = kubernetes_secret_v1.postgres_owner[0].metadata[0].name }
      }]
    }
    backups = { enabled = false }
  })]

  depends_on = [helm_release.cnpg_operator]
}

resource "kubernetes_network_policy_v1" "postgres" {
  count = local.bundled_pg ? 1 : 0

  metadata {
    name      = "qod-postgres"
    namespace = kubernetes_namespace_v1.data[0].metadata[0].name
  }

  spec {
    pod_selector {
      match_labels = { "cnpg.io/cluster" = local.pg_cluster }
    }
    policy_types = ["Ingress"]

    # QoD managers and query pods
    ingress {
      ports {
        port     = "5432"
        protocol = "TCP"
      }
      from {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = var.namespace }
        }
      }
      dynamic "from" {
        for_each = local.postgres_pod_cidrs
        content {
          ip_block {
            cidr = from.value
          }
        }
      }
    }

    # The operator only needs the instance status port
    ingress {
      ports {
        port     = "8000"
        protocol = "TCP"
      }
      from {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = "cnpg-system" }
        }
      }
    }

    # Replication and peer status between the cluster's own instances
    ingress {
      ports {
        port     = "5432"
        protocol = "TCP"
      }
      ports {
        port     = "8000"
        protocol = "TCP"
      }
      from {
        pod_selector {
          match_labels = { "cnpg.io/cluster" = local.pg_cluster }
        }
      }
    }
  }
}
