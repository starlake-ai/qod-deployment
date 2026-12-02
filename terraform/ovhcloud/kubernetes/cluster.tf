locals {
  zones = var.availability_zone != "" ? [var.availability_zone] : null

  # Echoed in query_pool_placement: QoD pins a pool's query pods with it.
  query_node_selector = { "qod.starlake.ai/pool" = "query" }
  query_taint         = { key = "qod.starlake.ai/query", value = "true", effect = "NoSchedule" }
}

resource "ovh_cloud_project_kube" "this" {
  service_name       = var.service_name
  name               = var.name
  region             = var.region
  plan               = var.plan
  version            = var.kubernetes_version != "" ? var.kubernetes_version : null
  private_network_id = module.network.network_openstack_id
  nodes_subnet_id    = module.network.subnet_id

  # Free plan: nodes keep their own public IP as default route, so S3 traffic
  # does not go through the gateway (Gateway S: 200 Mbps). The subnet route
  # still carries the database traffic privately. Standard-plan nodes have no
  # public IP and egress through the gateway whatever this says.
  private_network_configuration {
    default_vrack_gateway              = ""
    private_network_routing_as_default = false
  }

  depends_on = [module.network]
}

resource "ovh_cloud_project_kube_nodepool" "system" {
  service_name       = var.service_name
  kube_id            = ovh_cloud_project_kube.this.id
  name               = "${var.name}-system"
  flavor_name        = var.system_pool.flavor
  desired_nodes      = var.system_pool.nodes
  min_nodes          = var.system_pool.nodes
  max_nodes          = var.system_pool.nodes
  autoscale          = false
  availability_zones = local.zones

  template {
    metadata {
      labels      = { "qod.starlake.ai/pool" = "system" }
      annotations = {}
      finalizers  = []
    }
    spec {
      unschedulable = false
      taints        = []
    }
  }
}

# Query pods spill to the root disk: non-flex flavors only (variables.tf).
# MKS system pods tolerate only CriticalAddonsOnly, so the taint keeps them,
# and the managers, on the system pool.
resource "ovh_cloud_project_kube_nodepool" "query" {
  service_name       = var.service_name
  kube_id            = ovh_cloud_project_kube.this.id
  name               = "${var.name}-query"
  flavor_name        = var.query_pool.flavor
  desired_nodes      = var.query_pool.nodes
  min_nodes          = var.query_pool.nodes
  max_nodes          = var.query_pool.nodes
  autoscale          = false
  availability_zones = local.zones

  template {
    metadata {
      labels      = local.query_node_selector
      annotations = {}
      finalizers  = []
    }
    spec {
      unschedulable = false
      taints        = [local.query_taint]
    }
  }

  # Standard plan: nodes have no public IP. A floating IP per query node gives
  # its S3 traffic the node's bandwidth instead of the gateway's.
  dynamic "attach_floating_ips" {
    for_each = var.plan == "standard" ? [1] : []
    content {
      enabled = true
    }
  }
}

# Destroy runs in reverse order: the QoD module (Services, namespaces, PVCs)
# goes first, then this waits so the Cinder CSI driver deletes the released
# volumes (Prometheus, Loki) while the cluster still runs it, then the node
# pools and the cluster go.
resource "time_sleep" "volume_release" {
  destroy_duration = "90s"

  depends_on = [ovh_cloud_project_kube_nodepool.system, ovh_cloud_project_kube_nodepool.query]
}
