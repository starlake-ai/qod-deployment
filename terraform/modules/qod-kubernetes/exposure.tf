locals {
  expose_clients = length(var.flightsql_allowed_cidrs) > 0
  is_lb          = var.lb_service_type == "LoadBalancer"
}

# --- Services -----------------------------------------------------------------
# Owned here, not by the chart: the chart has no source-range setting, and a
# Service Terraform owns is destroyed before the network that holds its load
# balancer. TCP passthrough keeps each client connection on one manager.

resource "kubernetes_service_v1" "client" {
  count = local.expose_clients ? 1 : 0

  metadata {
    name        = "qod-client"
    namespace   = local.ns
    annotations = var.lb_annotations
  }

  spec {
    type                        = var.lb_service_type
    selector                    = local.manager_labels
    external_traffic_policy     = "Local"
    load_balancer_source_ranges = local.is_lb ? var.flightsql_allowed_cidrs : null

    port {
      name        = "flightsql"
      port        = 31338
      target_port = "flightsql"
      protocol    = "TCP"
    }
    port {
      name        = "quack"
      port        = 9494
      target_port = "quack"
      protocol    = "TCP"
    }
  }

  wait_for_load_balancer = local.is_lb
  depends_on             = [helm_release.qod]
}

resource "kubernetes_service_v1" "admin_ui" {
  count = var.rest_ui_public ? 1 : 0

  metadata {
    name        = "qod-admin-ui"
    namespace   = local.ns
    annotations = var.lb_annotations
  }

  spec {
    type                        = var.lb_service_type
    selector                    = local.manager_labels
    external_traffic_policy     = "Local"
    load_balancer_source_ranges = local.is_lb ? [var.operator_cidr] : null

    port {
      name        = "rest"
      port        = 20900
      target_port = "rest-ui"
      protocol    = "TCP"
    }
  }

  wait_for_load_balancer = local.is_lb
  depends_on             = [helm_release.qod]
}

# --- Ingress policies -----------------------------------------------------------
# Per port, so data clients never reach 20900 and the operator range never
# reaches the data ports. NetworkPolicies match container port names.

resource "kubernetes_network_policy_v1" "client_ingress" {
  count = local.expose_clients ? 1 : 0

  metadata {
    name      = "qod-client-ingress"
    namespace = local.ns
  }

  spec {
    pod_selector {
      match_labels = local.manager_labels
    }
    policy_types = ["Ingress"]

    ingress {
      ports {
        port     = "flightsql"
        protocol = "TCP"
      }
      ports {
        port     = "quack"
        protocol = "TCP"
      }

      dynamic "from" {
        for_each = var.flightsql_allowed_cidrs
        content {
          ip_block {
            cidr = from.value
          }
        }
      }

      # A source-NATing load balancer delivers every client from these;
      # loadBalancerSourceRanges filters the clients there.
      dynamic "from" {
        for_each = local.is_lb ? var.lb_snat_cidrs : []
        content {
          ip_block {
            cidr = from.value
          }
        }
      }

      dynamic "from" {
        for_each = var.client_extra_peers
        content {
          dynamic "namespace_selector" {
            for_each = length(from.value.namespace_labels) > 0 ? [from.value.namespace_labels] : []
            content {
              match_labels = namespace_selector.value
            }
          }
          dynamic "pod_selector" {
            for_each = length(from.value.pod_labels) > 0 ? [from.value.pod_labels] : []
            content {
              match_labels = pod_selector.value
            }
          }
        }
      }
    }
  }
}

resource "kubernetes_network_policy_v1" "admin_ingress" {
  count = var.rest_ui_public ? 1 : 0

  metadata {
    name      = "qod-admin-ingress"
    namespace = local.ns
  }

  spec {
    pod_selector {
      match_labels = local.manager_labels
    }
    policy_types = ["Ingress"]

    ingress {
      ports {
        port     = "rest-ui"
        protocol = "TCP"
      }

      from {
        ip_block {
          cidr = var.operator_cidr
        }
      }

      # A source-NATing load balancer delivers every client from these;
      # loadBalancerSourceRanges filters the clients there.
      dynamic "from" {
        for_each = local.is_lb ? var.lb_snat_cidrs : []
        content {
          ip_block {
            cidr = from.value
          }
        }
      }

      dynamic "from" {
        for_each = var.client_extra_peers
        content {
          dynamic "namespace_selector" {
            for_each = length(from.value.namespace_labels) > 0 ? [from.value.namespace_labels] : []
            content {
              match_labels = namespace_selector.value
            }
          }
          dynamic "pod_selector" {
            for_each = length(from.value.pod_labels) > 0 ? [from.value.pod_labels] : []
            content {
              match_labels = pod_selector.value
            }
          }
        }
      }
    }
  }
}
