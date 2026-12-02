locals {
  s3 = local.bundled_s3 ? {
    endpoint  = "http://qod-seaweedfs-s3.${var.data_namespace}.svc:8333"
    region    = "us-east-1"
    url_style = "path"
    use_ssl   = false
    } : {
    endpoint  = try(var.external_s3.endpoint, "")
    region    = try(var.external_s3.region, "us-east-1")
    url_style = try(var.external_s3.url_style, "path")
    use_ssl   = try(var.external_s3.use_ssl, true)
  }
  bucket        = local.bundled_s3 ? var.bucket_name : try(var.external_s3.bucket, "")
  data_path     = "s3://${local.bucket}/qod"
  s3_access_key = local.bundled_s3 ? random_password.s3_access_key[0].result : var.external_s3_access_key
  s3_secret_key = local.bundled_s3 ? random_password.s3_secret_key[0].result : var.external_s3_secret_key

  # The chart opens 443 to object stores; anything else needs a rule.
  external_s3_port = local.bundled_s3 ? 0 : try(
    tonumber(regex("^[a-z]+://[^/:]+:([0-9]+)", var.external_s3.endpoint)[0]),
    try(var.external_s3.use_ssl, true) ? 443 : 80,
  )

  # concat of two conditionals: a single conditional between these two
  # object shapes would be rejected as inconsistent types.
  extra_egress = concat(
    local.bundled_s3 ? [{
      port             = 8333
      cidrs            = []
      namespace_labels = { "kubernetes.io/metadata.name" = var.data_namespace }
      pod_labels       = { "app.kubernetes.io/name" = "seaweedfs", "app.kubernetes.io/component" = "filer" }
    }] : [],
    # Port-only: the module opens it to every IPv4 address except IMDS
    # (169.254.169.254), which would otherwise answer on 80.
    !local.bundled_s3 && local.external_s3_port != 443 ? [{
      port             = local.external_s3_port
      cidrs            = []
      namespace_labels = {}
      pod_labels       = {}
    }] : [],
  )
}

resource "random_password" "s3_access_key" {
  count   = local.bundled_s3 ? 1 : 0
  length  = 20
  special = false
  lower   = false
}

resource "random_password" "s3_secret_key" {
  count   = local.bundled_s3 ? 1 : 0
  length  = 40
  special = false
}

resource "kubernetes_secret_v1" "seaweedfs_s3" {
  count = local.bundled_s3 ? 1 : 0

  metadata {
    name      = "qod-seaweedfs-s3"
    namespace = kubernetes_namespace_v1.data[0].metadata[0].name
  }
  data = {
    seaweedfs_s3_config = jsonencode({
      identities = [{
        name        = "qod"
        credentials = [{ accessKey = random_password.s3_access_key[0].result, secretKey = random_password.s3_secret_key[0].result }]
        actions     = ["Admin", "Read", "List", "Tagging", "Write"]
      }]
    })
  }
}

resource "helm_release" "seaweedfs" {
  count = local.bundled_s3 ? 1 : 0

  name       = "qod-seaweedfs"
  namespace  = kubernetes_namespace_v1.data[0].metadata[0].name
  repository = "https://seaweedfs.github.io/seaweedfs/helm"
  chart      = "seaweedfs"
  version    = "4.56.0"
  wait       = true
  timeout    = 900

  values = [yamlencode({
    global = {
      seaweedfs = {
        enableReplication    = local.d.seaweedfs_volumes > 1
        replicationPlacement = "001" # one extra copy on another volume server
      }
    }
    master = {
      replicas = local.d.seaweedfs_masters
      data     = { type = "persistentVolumeClaim", size = "1Gi", storageClass = local.storage_class }
      logs     = { type = "emptyDir" }
    }
    volume = {
      replicas = local.d.seaweedfs_volumes
      dataDirs = [{ name = "data", type = "persistentVolumeClaim", size = var.s3_volume_size, storageClass = local.s3_storage_class, maxVolumes = 0 }]
      logs     = { type = "emptyDir" }
    }
    filer = {
      replicas = 1
      data     = { type = "persistentVolumeClaim", size = "5Gi", storageClass = local.storage_class }
      logs     = { type = "emptyDir" }
      s3 = {
        enabled              = true
        enableAuth           = true
        existingConfigSecret = kubernetes_secret_v1.seaweedfs_s3[0].metadata[0].name
        createBuckets        = [{ name = var.bucket_name }]
      }
    }
    # SeaweedFS admits its own pods; add QoD's on the S3 port only.
    networkPolicy = {
      enabled = true
      extraIngress = [{
        from  = [{ namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = var.namespace } } }]
        ports = [{ protocol = "TCP", port = 8333 }]
      }]
    }
  })]
}
