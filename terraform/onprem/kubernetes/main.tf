locals {
  defaults = {
    k3s     = { storage_class = "local-path", postgres_instances = 1, seaweedfs_masters = 1, seaweedfs_volumes = 1, pod_cidrs = ["10.42.0.0/16"] }
    generic = { storage_class = "", postgres_instances = 2, seaweedfs_masters = 3, seaweedfs_volumes = 3, pod_cidrs = [] }
  }
  d = local.defaults[var.distribution]

  storage_class      = var.storage_class != "" ? var.storage_class : local.d.storage_class
  s3_storage_class   = var.object_storage_tier == "high_performance" ? var.fast_storage_class : local.storage_class
  postgres_instances = var.postgres_instances > 0 ? var.postgres_instances : local.d.postgres_instances
  lb_service_type    = var.lb_service_type != "" ? var.lb_service_type : "LoadBalancer"

  bundled_pg = var.postgres_mode == "bundled"
  bundled_s3 = var.object_store_mode == "bundled"

  # k3s ServiceLB forwards client traffic from svclb pods in kube-system; they
  # enforce loadBalancerSourceRanges themselves, then the NetworkPolicy must
  # admit them.
  svclb_peers = var.distribution == "k3s" && local.lb_service_type == "LoadBalancer" ? [{
    namespace_labels = { "kubernetes.io/metadata.name" = "kube-system" }
    pod_labels       = { "svccontroller.k3s.cattle.io/svcnamespace" = var.namespace }
  }] : []

  # The managers create query pods through the API server. Most policy
  # engines (Calico, Cilium, kube-router) filter after kube-proxy's DNAT and
  # see the endpoint addresses; the Amazon VPC CNI agent filters before it and
  # sees the kubernetes Service IP (on 443). Allow both. The ClusterIP is
  # stable; the endpoints may move (EKS moves them), so re-apply after that.
  api_ips      = flatten([for s in try(data.kubernetes_endpoints_v1.api.subset, []) : [for a in s.address : "${a.ip}/32"]])
  api_ports    = distinct(flatten([for s in try(data.kubernetes_endpoints_v1.api.subset, []) : [for p in s.port : p.port]]))
  api_svc_ip   = try(data.kubernetes_service_v1.api.spec[0].cluster_ip, "")
  api_svc_cidr = "${local.api_svc_ip}/${strcontains(local.api_svc_ip, ":") ? 128 : 32}"
  api_cidrs    = distinct(concat(local.api_ips, can(cidrhost(local.api_svc_cidr, 0)) ? [local.api_svc_cidr] : []))
  # No endpoints: the ClusterIP alone would not do for most engines, so fall
  # back to every address on both API ports.
  kube_api = length(local.api_ips) > 0 ? {
    cidrs = local.api_cidrs
    ports = distinct(concat([443], local.api_ports))
    } : {
    cidrs = ["0.0.0.0/0"]
    ports = [443, 6443]
  }
}

data "kubernetes_endpoints_v1" "api" {
  metadata {
    name      = "kubernetes"
    namespace = "default"
  }
}

data "kubernetes_service_v1" "api" {
  metadata {
    name      = "kubernetes"
    namespace = "default"
  }
}

resource "kubernetes_namespace_v1" "data" {
  count = local.bundled_pg || local.bundled_s3 ? 1 : 0

  metadata {
    name = var.data_namespace
  }

  depends_on = [terraform_data.inputs]
}
