locals {
  release  = "qod"
  fullname = "qod-quack-on-demand" # the chart's fullname for release "qod"
  ns       = kubernetes_namespace_v1.qod.metadata[0].name

  manager_labels = {
    "app.kubernetes.io/name"     = "quack-on-demand"
    "app.kubernetes.io/instance" = local.release
  }
  # QoD labels every query pod it spawns with this (QOD_K8S_POD_LABEL default).
  query_pod_labels = { "managed-by" = "quack-on-demand" }
  # Port QoD's Kubernetes backend gives every query pod (QOD_K8S_QUACK_PORT default).
  query_pod_port = 8080
  # Charts before 0.16.2 open networkPolicy.nodePortRange (21900-22500 by
  # default) between managers and query pods, which listen on 8080, so the
  # module sets the range to that port. From 0.16.2 the chart opens the query
  # pods' port itself and refuses the value, so the module leaves it out.
  qod_version_parts      = [for p in split(".", var.qod_version) : tonumber(p)]
  qod_version_number     = local.qod_version_parts[0] * 1000000 + local.qod_version_parts[1] * 1000 + local.qod_version_parts[2]
  chart_takes_port_range = local.qod_version_number < 16002
  # In-cluster clients (a notebook, a BI pod) carry this label to reach the managers.
  client_label = "qod.starlake.ai/client"

  # Constant names: the Helm values reference these, so they depend on inputs only.
  secret_names = {
    admin    = "qod-admin"
    postgres = "qod-postgres"
    s3       = "qod-s3"
    tls      = "qod-tls"
  }

  admin_password = var.admin_password != "" ? var.admin_password : random_password.admin.result
  # A caller that passes generated keys (unknown at plan) sets s3_static_credentials,
  # because count cannot depend on an unknown value.
  # nonsensitive() wraps both paths: a bool derived from a sensitive key would
  # otherwise mark the Helm values (sensitive) and hide the whole plan diff.
  s3_keys = nonsensitive(var.s3_static_credentials != null ? var.s3_static_credentials : var.s3_access_key != "")

  self_signed  = var.tls_mode == "self-signed"
  tls_cert_pem = local.self_signed ? tls_self_signed_cert.qod[0].cert_pem : var.tls_cert_pem
  tls_key_pem  = local.self_signed ? tls_private_key.qod[0].private_key_pem_pkcs8 : var.tls_key_pem

  telemetry_enabled   = var.telemetry_destination != "none"
  telemetry_namespace = var.telemetry_namespace != "" ? var.telemetry_namespace : "${var.namespace}-telemetry"

  # The cloud instance metadata service (AWS, GCP, Azure, OpenStack) hands out
  # the node's credentials. No egress rule this module renders may reach it:
  # query pods run user SQL.
  imds_cidr = "169.254.169.254/32"

  # An entry with no cidrs and no labels would render an empty "to", which a
  # NetworkPolicy reads as every destination, IMDS included. It becomes every
  # IPv4 address instead, and the IMDS exception below then applies. Cilium
  # does not match pods or host-network IPs with CIDR rules, so such an entry
  # also gets a second peer, every pod in every namespace (any_pod): an
  # in-cluster store on a non-443 port stays reachable. IMDS is not a pod.
  extra_egress = [for r in var.extra_egress : merge(r, {
    any_pod = length(r.cidrs) + length(r.namespace_labels) + length(r.pod_labels) == 0
    cidrs   = length(r.cidrs) + length(r.namespace_labels) + length(r.pod_labels) == 0 ? ["0.0.0.0/0"] : r.cidrs
  })]

  # The except list of every IPv4 CIDR this module renders: IMDS whenever the
  # CIDR holds it (0.0.0.0/0 above all). Only an explicit 169.254.169.254/32
  # opens it. Lists parallel to the CIDR lists, never a map keyed by CIDR: a
  # cloud stack's CIDRs (a private API endpoint) can be unknown until apply.
  kube_api_except = [for c in var.kube_api.cidrs : (
    !strcontains(c, ":") && tonumber(split("/", c)[1]) < 32 &&
    cidrhost("169.254.169.254/${split("/", c)[1]}", 0) == cidrhost(c, 0)
  ) ? [local.imds_cidr] : []]
  extra_egress_except = [for r in local.extra_egress : [for c in r.cidrs : (
    !strcontains(c, ":") && tonumber(split("/", c)[1]) < 32 &&
    cidrhost("169.254.169.254/${split("/", c)[1]}", 0) == cidrhost(c, 0)
  ) ? [local.imds_cidr] : []]]
}

resource "kubernetes_namespace_v1" "qod" {
  metadata {
    name = var.namespace
    labels = {
      "pod-security.kubernetes.io/enforce" = "baseline"
      "pod-security.kubernetes.io/warn"    = "restricted"
    }
  }

  depends_on = [terraform_data.inputs]
}

resource "random_password" "admin" {
  length  = 24
  special = false
}

resource "kubernetes_secret_v1" "admin" {
  metadata {
    name      = local.secret_names.admin
    namespace = local.ns
  }
  data = { password = local.admin_password }
}

resource "kubernetes_secret_v1" "postgres" {
  metadata {
    name      = local.secret_names.postgres
    namespace = local.ns
  }
  data = { password = var.postgres_password }
}

resource "kubernetes_secret_v1" "s3" {
  count = local.s3_keys ? 1 : 0

  metadata {
    name      = local.secret_names.s3
    namespace = local.ns
  }
  data = {
    accessKey = var.s3_access_key
    secretKey = var.s3_secret_key
  }
}

# One pair for every manager replica: behind a load balancer a client meets any
# of them, and DuckDB pins a single fingerprint. Same shape as QoD's own
# self-signed certificate and the fleet stacks': RSA, PKCS#8, localhost, 10 years.
resource "tls_private_key" "qod" {
  count     = local.self_signed ? 1 : 0
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_self_signed_cert" "qod" {
  count           = local.self_signed ? 1 : 0
  private_key_pem = tls_private_key.qod[0].private_key_pem

  subject {
    common_name = "localhost"
  }
  dns_names             = ["localhost"]
  ip_addresses          = ["127.0.0.1"]
  validity_period_hours = 87600
  allowed_uses          = ["digital_signature", "key_encipherment", "server_auth"]
}

resource "kubernetes_secret_v1" "tls" {
  metadata {
    name      = local.secret_names.tls
    namespace = local.ns
  }
  type = "kubernetes.io/tls"
  data = {
    "tls.crt" = local.tls_cert_pem
    "tls.key" = local.tls_key_pem
  }
}

# QoD's query pods declare no resource requests. Without a default the
# scheduler stacks them on one node. Requests only: no default limit, so
# query pods are never throttled.
resource "kubernetes_limit_range_v1" "query_defaults" {
  metadata {
    name      = "qod-query-defaults"
    namespace = local.ns
  }
  spec {
    limit {
      type = "Container"
      default_request = {
        cpu    = var.query_default_cpu
        memory = var.query_default_memory
      }
    }
  }
}

# Managers create query pods through the Kubernetes API and may reach the
# object store; the chart's manager policy opens neither. NetworkPolicies add
# up, so this one only widens the chart's.
resource "kubernetes_network_policy_v1" "manager_egress" {
  metadata {
    name      = "qod-manager-egress"
    namespace = local.ns
  }

  spec {
    pod_selector {
      match_labels = local.manager_labels
    }
    policy_types = ["Egress"]

    egress {
      dynamic "ports" {
        for_each = var.kube_api.ports
        content {
          port     = tostring(ports.value)
          protocol = "TCP"
        }
      }
      dynamic "to" {
        for_each = var.kube_api.cidrs
        content {
          ip_block {
            cidr   = to.value
            except = local.kube_api_except[to.key]
          }
        }
      }
    }

    dynamic "egress" {
      for_each = local.extra_egress
      content {
        ports {
          port     = tostring(egress.value.port)
          protocol = "TCP"
        }
        dynamic "to" {
          for_each = egress.value.cidrs
          content {
            ip_block {
              cidr   = to.value
              except = local.extra_egress_except[egress.key][to.key]
            }
          }
        }
        dynamic "to" {
          for_each = egress.value.any_pod ? [1] : []
          content {
            namespace_selector {}
          }
        }
        dynamic "to" {
          for_each = length(egress.value.namespace_labels) + length(egress.value.pod_labels) > 0 ? [egress.value] : []
          content {
            dynamic "namespace_selector" {
              for_each = length(to.value.namespace_labels) > 0 ? [to.value.namespace_labels] : []
              content {
                match_labels = namespace_selector.value
              }
            }
            dynamic "pod_selector" {
              for_each = length(to.value.pod_labels) > 0 ? [to.value.pod_labels] : []
              content {
                match_labels = pod_selector.value
              }
            }
          }
        }
      }
    }
  }
}
