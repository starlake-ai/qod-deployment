mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "random" {}
# The managers' pod annotation hashes the certificate, so the Helm values need
# it at plan time.
mock_provider "tls" {
  override_during = plan

  mock_resource "tls_self_signed_cert" {
    defaults = { cert_pem = "-----BEGIN CERTIFICATE-----\nmock\n-----END CERTIFICATE-----\n" }
  }
}

variables {
  postgres          = { host = "pg.example.internal", user = "qod" }
  postgres_password = "pg-password-for-tests"
  data_path         = "s3://qod-test/qod"
  s3                = { endpoint = "http://s3.example.internal:8333", url_style = "path", use_ssl = false }
  s3_access_key     = "AKIATESTKEY"
  s3_secret_key     = "s3-secret-for-tests"
  admin_password    = "admin-password-for-tests"
}

run "rejects_a_bad_cidr" {
  command = plan
  variables { flightsql_allowed_cidrs = ["not-a-cidr"] }
  expect_failures = [var.flightsql_allowed_cidrs]
}

run "rejects_a_short_admin_password" {
  command = plan
  variables { admin_password = "short" }
  expect_failures = [var.admin_password]
}

run "rest_ui_public_needs_operator_cidr" {
  command = plan
  variables { rest_ui_public = true }
  expect_failures = [terraform_data.inputs]
}

run "provided_tls_needs_a_pair" {
  command = plan
  variables { tls_mode = "provided" }
  expect_failures = [terraform_data.inputs]
}

run "s3_keys_go_in_pairs" {
  command = plan
  variables { s3_secret_key = "" }
  expect_failures = [terraform_data.inputs]
}

run "static_credentials_with_keys" {
  command = plan
  variables { s3_static_credentials = true }

  assert {
    condition     = length(kubernetes_secret_v1.s3) == 1
    error_message = "s3_static_credentials with keys creates the S3 Secret"
  }
}

run "static_credentials_without_keys_is_rejected" {
  command = plan

  variables {
    s3_static_credentials = true
    s3_access_key         = ""
    s3_secret_key         = ""
  }

  expect_failures = [terraform_data.inputs]
}

run "otlp_needs_an_endpoint" {
  command = plan
  variables { telemetry_destination = "otlp" }
  expect_failures = [terraform_data.inputs]
}

run "remote_write_needs_a_url" {
  command = plan
  variables { telemetry_destination = "remote_write" }
  expect_failures = [terraform_data.inputs]
}

run "rejects_an_empty_extra_peer" {
  command = plan
  variables { client_extra_peers = [{}] }
  expect_failures = [var.client_extra_peers]
}

run "release_defaults" {
  command = plan

  assert {
    condition     = kubernetes_namespace_v1.qod.metadata[0].labels["pod-security.kubernetes.io/enforce"] == "baseline"
    error_message = "the QoD namespace enforces the baseline Pod Security level"
  }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).replicaCount == 2
    error_message = "two managers by default (HA)"
  }

  assert {
    condition     = helm_release.qod.version == "0.16.1" && helm_release.qod.chart == "quack-on-demand"
    error_message = "the release pins the chart to qod_version"
  }

  assert {
    condition = (
      yamldecode(helm_release.qod.values[0]).quack.tls.enabled &&
      yamldecode(helm_release.qod.values[0]).flightsql.tls.enabled &&
      yamldecode(helm_release.qod.values[0]).flightsql.tls.existingSecret == "qod-tls"
    )
    error_message = "Flight SQL and Quack both serve TLS from the qod-tls Secret"
  }

  assert {
    condition     = length(tls_self_signed_cert.qod) == 1
    error_message = "self-signed mode generates one certificate for every manager"
  }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).podAnnotations["checksum/tls"] == sha256(tls_self_signed_cert.qod[0].cert_pem)
    error_message = "the managers' pod annotation tracks the self-signed certificate"
  }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).networkPolicy.enabled
    error_message = "the chart's NetworkPolicies are on"
  }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).networkPolicy.nodePortRange.from == 8080 && yamldecode(helm_release.qod.values[0]).networkPolicy.nodePortRange.to == 8080
    error_message = "with a chart before 0.16.2, managers reach query pods on 8080, the port the Kubernetes backend gives them"
  }

  assert {
    condition     = length(yamldecode(helm_release.qod.values[0]).networkPolicy.ingressFrom) == 1
    error_message = "without telemetry, the chart's ingress admits only pods labelled as QoD clients (never an empty list, which means everyone)"
  }

  assert {
    condition = (
      !strcontains(helm_release.qod.values[0], "pg-password-for-tests") &&
      !strcontains(helm_release.qod.values[0], "s3-secret-for-tests") &&
      !strcontains(helm_release.qod.values[0], "admin-password-for-tests")
    )
    error_message = "no secret value may appear in Helm values"
  }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).s3.existingSecret == "qod-s3"
    error_message = "S3 keys reach the chart through the qod-s3 Secret"
  }

  assert {
    condition     = kubernetes_limit_range_v1.query_defaults.spec[0].limit[0].default_request["memory"] == "8Gi"
    error_message = "query pods without requests get the default memory request"
  }
}

run "chart_0_16_2_opens_the_node_port_itself" {
  command = plan

  variables { qod_version = "0.16.2" }

  assert {
    condition     = !contains(keys(yamldecode(helm_release.qod.values[0]).networkPolicy), "nodePortRange")
    error_message = "from chart 0.16.2 the module sets no networkPolicy.nodePortRange, which the chart refuses"
  }
}

run "later_charts_get_no_port_range" {
  command = plan

  variables { qod_version = "1.0.0" }

  assert {
    condition     = !contains(keys(yamldecode(helm_release.qod.values[0]).networkPolicy), "nodePortRange")
    error_message = "a chart past 0.16.2 gets no networkPolicy.nodePortRange"
  }
}

run "chart_0_15_still_gets_the_port_range" {
  command = plan

  variables { qod_version = "0.15.3" }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).networkPolicy.nodePortRange.from == 8080
    error_message = "a chart before 0.16.2 still gets the range pinned to the query pods' port"
  }
}

run "pod_identity_has_no_s3_secret" {
  command = plan

  variables {
    s3_access_key = ""
    s3_secret_key = ""
  }

  assert {
    condition     = length(kubernetes_secret_v1.s3) == 0 && !can(yamldecode(helm_release.qod.values[0]).s3.existingSecret)
    error_message = "without keys, no S3 Secret: query pods use their credential chain"
  }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).s3.accessKey == ""
    error_message = "no access key is passed when using pod identity"
  }
}

run "provided_tls_skips_generation" {
  command = plan

  variables {
    tls_mode     = "provided"
    tls_cert_pem = "-----BEGIN CERTIFICATE-----\ntest\n-----END CERTIFICATE-----\n"
    tls_key_pem  = "-----BEGIN PRIVATE KEY-----\ntest\n-----END PRIVATE KEY-----\n"
  }

  assert {
    condition     = length(tls_self_signed_cert.qod) == 0 && length(tls_private_key.qod) == 0
    error_message = "provided mode generates nothing"
  }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).podAnnotations["checksum/tls"] == sha256("-----BEGIN CERTIFICATE-----\ntest\n-----END CERTIFICATE-----\n")
    error_message = "a new certificate changes the managers' pod annotation, which rolls them"
  }

  assert {
    condition     = keys(yamldecode(helm_release.qod.values[0]).podAnnotations) == ["checksum/tls"]
    error_message = "the certificate is the only checksum in Helm values: never a password or its hash"
  }
}

run "extra_egress_reaches_the_chart" {
  command = plan

  variables {
    extra_egress = [{
      port             = 8333
      namespace_labels = { "kubernetes.io/metadata.name" = "qod-data" }
      pod_labels       = { "app.kubernetes.io/name" = "seaweedfs" }
    }]
  }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).networkPolicy.extraEgress[0].ports[0].port == 8333
    error_message = "extra_egress is appended to the chart's query pod policy"
  }
}

run "kube_api_cidrs_cannot_be_empty" {
  command = plan
  variables { kube_api = { cidrs = [], ports = [6443] } }
  expect_failures = [var.kube_api]
}

run "manager_egress_shape" {
  command = plan

  variables {
    kube_api = { cidrs = ["192.0.2.10/32"], ports = [6443] }
    extra_egress = [{
      port             = 8333
      namespace_labels = { "kubernetes.io/metadata.name" = "qod-data" }
      pod_labels       = { "app.kubernetes.io/name" = "seaweedfs" }
    }]
  }

  assert {
    condition     = length(kubernetes_network_policy_v1.manager_egress.spec[0].egress) == 2
    error_message = "one egress rule for the Kubernetes API, one per extra_egress entry"
  }

  assert {
    condition     = kubernetes_network_policy_v1.manager_egress.spec[0].egress[0].to[0].ip_block[0].cidr == "192.0.2.10/32" && kubernetes_network_policy_v1.manager_egress.spec[0].egress[0].ports[0].port == "6443"
    error_message = "managers reach the API server addresses on its port only"
  }

  assert {
    condition     = kubernetes_network_policy_v1.manager_egress.spec[0].egress[1].to[0].pod_selector[0].match_labels["app.kubernetes.io/name"] == "seaweedfs"
    error_message = "extra_egress reaches the managers' policy with its selectors"
  }
}

run "port_only_extra_egress_keeps_imds_closed" {
  command = plan

  variables {
    kube_api     = { cidrs = ["192.0.2.10/32"], ports = [6443] }
    extra_egress = [{ port = 80 }]
  }

  assert {
    condition = (
      length(kubernetes_network_policy_v1.manager_egress.spec[0].egress[1].to) == 2 &&
      kubernetes_network_policy_v1.manager_egress.spec[0].egress[1].to[0].ip_block[0].cidr == "0.0.0.0/0" &&
      kubernetes_network_policy_v1.manager_egress.spec[0].egress[1].to[0].ip_block[0].except == tolist(["169.254.169.254/32"])
    )
    error_message = "a port-only entry opens every IPv4 address but IMDS to the managers, never an empty to (every destination)"
  }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).networkPolicy.extraEgress[0].to == [{ ipBlock = { cidr = "0.0.0.0/0", except = ["169.254.169.254/32"] } }, { namespaceSelector = {} }]
    error_message = "a port-only entry opens every IPv4 address but IMDS, plus every pod, to the query pods, never an empty to (every destination)"
  }

  assert {
    condition = (
      length(kubernetes_network_policy_v1.manager_egress.spec[0].egress[1].to[1].namespace_selector) == 1 &&
      length(kubernetes_network_policy_v1.manager_egress.spec[0].egress[1].to[1].ip_block) == 0 &&
      kubernetes_network_policy_v1.manager_egress.spec[0].egress[1].to[0].ip_block[0].except == tolist(["169.254.169.254/32"])
    )
    error_message = "a port-only entry carries the IMDS-excepting ipBlock and the all-namespaces selector, as separate peers"
  }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).networkPolicy.extraEgress[0].ports == [{ protocol = "TCP", port = 80 }]
    error_message = "the port-only entry keeps its port"
  }

  assert {
    condition     = length(kubernetes_network_policy_v1.manager_egress.spec[0].egress[0].to[0].ip_block[0].except) == 0
    error_message = "an API server /32 needs no IMDS exception"
  }
}

run "default_kube_api_keeps_imds_closed" {
  command = plan

  assert {
    condition = (
      kubernetes_network_policy_v1.manager_egress.spec[0].egress[0].to[0].ip_block[0].cidr == "0.0.0.0/0" &&
      kubernetes_network_policy_v1.manager_egress.spec[0].egress[0].to[0].ip_block[0].except == tolist(["169.254.169.254/32"])
    )
    error_message = "the 0.0.0.0/0 API fallback excludes IMDS"
  }
}

run "imds_exception_follows_the_cidr" {
  command = plan

  variables {
    extra_egress = [
      { port = 9000, cidrs = ["198.51.100.0/24"] },
      { port = 80, cidrs = ["169.254.0.0/16"] },
      { port = 80, cidrs = ["169.254.169.254/32"] },
      { port = 8333, namespace_labels = { "kubernetes.io/metadata.name" = "qod-data" } },
    ]
  }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).networkPolicy.extraEgress[0].to == [{ ipBlock = { cidr = "198.51.100.0/24" } }]
    error_message = "a CIDR without the IMDS address carries no exception"
  }

  assert {
    condition = (
      yamldecode(helm_release.qod.values[0]).networkPolicy.extraEgress[1].to == [{ ipBlock = { cidr = "169.254.0.0/16", except = ["169.254.169.254/32"] } }] &&
      kubernetes_network_policy_v1.manager_egress.spec[0].egress[2].to[0].ip_block[0].except == tolist(["169.254.169.254/32"])
    )
    error_message = "any wider CIDR holding the IMDS address excludes it, for query pods and managers"
  }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).networkPolicy.extraEgress[2].to == [{ ipBlock = { cidr = "169.254.169.254/32" } }]
    error_message = "only an explicit 169.254.169.254/32 opens IMDS"
  }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).networkPolicy.extraEgress[3].to == [{ namespaceSelector = { matchLabels = { "kubernetes.io/metadata.name" = "qod-data" } } }]
    error_message = "a selector-only entry gets no ipBlock"
  }
}

run "closed_by_default" {
  command = plan

  assert {
    condition     = length(kubernetes_service_v1.client) == 0 && length(kubernetes_service_v1.admin_ui) == 0
    error_message = "with no flightsql_allowed_cidrs and rest_ui_public off, nothing is exposed"
  }

  assert {
    condition     = length(kubernetes_network_policy_v1.client_ingress) == 0 && length(kubernetes_network_policy_v1.admin_ingress) == 0
    error_message = "no outside ingress is admitted by default"
  }
}

run "clients_allowed" {
  command = plan

  variables {
    flightsql_allowed_cidrs = ["198.51.100.0/24"]
  }

  assert {
    condition     = length(kubernetes_service_v1.client) == 1 && kubernetes_service_v1.client[0].spec[0].type == "LoadBalancer"
    error_message = "allowed CIDRs create one LoadBalancer Service"
  }

  assert {
    condition     = toset(kubernetes_service_v1.client[0].spec[0].load_balancer_source_ranges) == toset(["198.51.100.0/24"])
    error_message = "the load balancer admits the allowed CIDRs only"
  }

  assert {
    condition     = kubernetes_service_v1.client[0].spec[0].external_traffic_policy == "Local"
    error_message = "externalTrafficPolicy Local keeps client IPs for the NetworkPolicy"
  }

  assert {
    condition     = [for p in kubernetes_service_v1.client[0].spec[0].port : p.port] == [31338, 9494]
    error_message = "the client Service carries Flight SQL and Quack only"
  }

  assert {
    condition     = kubernetes_network_policy_v1.client_ingress[0].spec[0].ingress[0].from[0].ip_block[0].cidr == "198.51.100.0/24"
    error_message = "the client policy admits the allowed CIDRs"
  }

  assert {
    condition     = length(kubernetes_service_v1.admin_ui) == 0
    error_message = "the admin port stays private unless rest_ui_public"
  }

  assert {
    condition     = [for p in kubernetes_network_policy_v1.client_ingress[0].spec[0].ingress[0].ports : p.port] == ["flightsql", "quack"]
    error_message = "the client policy admits the data ports only, never rest-ui"
  }
}

run "admin_ui_public" {
  command = plan

  variables {
    rest_ui_public = true
    operator_cidr  = "203.0.113.4/32"
  }

  assert {
    condition     = toset(kubernetes_service_v1.admin_ui[0].spec[0].load_balancer_source_ranges) == toset(["203.0.113.4/32"])
    error_message = "the admin Service opens to operator_cidr only"
  }

  assert {
    condition     = [for p in kubernetes_service_v1.admin_ui[0].spec[0].port : p.port] == [20900]
    error_message = "the admin Service carries 20900 only"
  }

  assert {
    condition     = length(kubernetes_service_v1.client) == 0
    error_message = "the admin Service does not expose the data ports"
  }

  assert {
    condition     = [for p in kubernetes_network_policy_v1.admin_ingress[0].spec[0].ingress[0].ports : p.port] == ["rest-ui"]
    error_message = "the admin policy admits 20900 (rest-ui) only, never the data ports"
  }

  assert {
    condition     = kubernetes_network_policy_v1.admin_ingress[0].spec[0].ingress[0].from[0].ip_block[0].cidr == "203.0.113.4/32"
    error_message = "the admin policy admits operator_cidr"
  }

  assert {
    condition     = length(kubernetes_network_policy_v1.client_ingress) == 0
    error_message = "the operator range is not admitted to the data ports"
  }
}

run "node_port" {
  command = plan

  variables {
    flightsql_allowed_cidrs = ["198.51.100.0/24"]
    lb_service_type         = "NodePort"
  }

  assert {
    condition     = kubernetes_service_v1.client[0].spec[0].type == "NodePort"
    error_message = "NodePort when the cluster has no load balancer"
  }

  assert {
    condition     = kubernetes_network_policy_v1.client_ingress[0].spec[0].ingress[0].from[0].ip_block[0].cidr == "198.51.100.0/24"
    error_message = "on NodePort the NetworkPolicy alone filters clients"
  }

  assert {
    condition     = kubernetes_service_v1.client[0].spec[0].load_balancer_source_ranges == null || length(kubernetes_service_v1.client[0].spec[0].load_balancer_source_ranges) == 0
    error_message = "NodePort carries no load balancer source ranges"
  }

  assert {
    condition     = kubernetes_service_v1.client[0].spec[0].external_traffic_policy == "Local"
    error_message = "NodePort keeps client IPs too, so the NetworkPolicy can filter them"
  }
}

run "extra_peers" {
  command = plan

  variables {
    flightsql_allowed_cidrs = ["198.51.100.0/24"]
    client_extra_peers = [{
      namespace_labels = { "kubernetes.io/metadata.name" = "kube-system" }
      pod_labels       = { "svccontroller.k3s.cattle.io/svcnamespace" = "qod" }
    }]
  }

  assert {
    condition     = length(kubernetes_network_policy_v1.client_ingress[0].spec[0].ingress[0].from) == 2
    error_message = "the client policy admits the allowed CIDRs and the extra peer"
  }

  assert {
    condition = (
      kubernetes_network_policy_v1.client_ingress[0].spec[0].ingress[0].from[1].namespace_selector[0].match_labels["kubernetes.io/metadata.name"] == "kube-system" &&
      kubernetes_network_policy_v1.client_ingress[0].spec[0].ingress[0].from[1].pod_selector[0].match_labels["svccontroller.k3s.cattle.io/svcnamespace"] == "qod"
    )
    error_message = "an extra peer is one element holding both selectors (AND), not two peers (OR)"
  }
}

run "lb_annotations_reach_both_services" {
  command = plan

  variables {
    flightsql_allowed_cidrs = ["198.51.100.0/24"]
    rest_ui_public          = true
    operator_cidr           = "203.0.113.4/32"
    lb_annotations          = { "service.beta.kubernetes.io/aws-load-balancer-type" = "nlb" }
  }

  assert {
    condition     = kubernetes_service_v1.client[0].metadata[0].annotations["service.beta.kubernetes.io/aws-load-balancer-type"] == "nlb"
    error_message = "lb_annotations reach the client Service"
  }

  assert {
    condition     = kubernetes_service_v1.admin_ui[0].metadata[0].annotations["service.beta.kubernetes.io/aws-load-balancer-type"] == "nlb"
    error_message = "lb_annotations reach the admin Service"
  }
}

run "lb_snat_cidrs" {
  command = plan

  variables {
    flightsql_allowed_cidrs = ["198.51.100.0/24"]
    rest_ui_public          = true
    operator_cidr           = "203.0.113.4/32"
    lb_snat_cidrs           = ["192.0.2.9/32"]
  }

  assert {
    condition     = [for f in kubernetes_network_policy_v1.client_ingress[0].spec[0].ingress[0].from : f.ip_block[0].cidr] == ["198.51.100.0/24", "192.0.2.9/32"]
    error_message = "the client policy admits the allowed CIDRs and the load balancer's SNAT address"
  }

  assert {
    condition = (
      length(kubernetes_network_policy_v1.client_ingress[0].spec[0].ingress) == 1 &&
      join(",", sort([for p in kubernetes_network_policy_v1.client_ingress[0].spec[0].ingress[0].ports : p.port])) == "flightsql,quack"
    )
    error_message = "the client policy admits the SNAT address on Flight SQL and Quack only"
  }

  assert {
    condition     = [for f in kubernetes_network_policy_v1.admin_ingress[0].spec[0].ingress[0].from : f.ip_block[0].cidr] == ["203.0.113.4/32", "192.0.2.9/32"]
    error_message = "the admin policy admits the operator range and the load balancer's SNAT address"
  }

  assert {
    condition = (
      length(kubernetes_network_policy_v1.admin_ingress[0].spec[0].ingress) == 1 &&
      [for p in kubernetes_network_policy_v1.admin_ingress[0].spec[0].ingress[0].ports : p.port] == ["rest-ui"]
    )
    error_message = "the admin policy admits the SNAT address on 20900 only"
  }

  assert {
    condition = (
      kubernetes_service_v1.client[0].spec[0].load_balancer_source_ranges == toset(["198.51.100.0/24"]) &&
      kubernetes_service_v1.admin_ui[0].spec[0].load_balancer_source_ranges == toset(["203.0.113.4/32"])
    )
    error_message = "the SNAT address never widens the load balancers' source ranges"
  }
}

run "lb_snat_cidrs_without_the_admin_service" {
  command = plan

  variables {
    flightsql_allowed_cidrs = ["198.51.100.0/24"]
    lb_snat_cidrs           = ["192.0.2.9/32"]
  }

  assert {
    condition     = length(kubernetes_network_policy_v1.admin_ingress) == 0 && length(kubernetes_service_v1.admin_ui) == 0
    error_message = "the SNAT address does not open 20900 without rest_ui_public"
  }
}

run "lb_snat_cidrs_ignored_on_node_port" {
  command = plan

  variables {
    flightsql_allowed_cidrs = ["198.51.100.0/24"]
    lb_service_type         = "NodePort"
    lb_snat_cidrs           = ["192.0.2.9/32"]
  }

  assert {
    condition     = length(kubernetes_network_policy_v1.client_ingress[0].spec[0].ingress[0].from) == 1
    error_message = "without a load balancer there is no SNAT address to admit"
  }
}

run "rejects_a_bad_snat_cidr" {
  command = plan
  variables { lb_snat_cidrs = ["192.0.2.9"] }
  expect_failures = [var.lb_snat_cidrs]
}

run "telemetry_none_installs_nothing" {
  command = plan

  assert {
    condition     = length(kubernetes_namespace_v1.telemetry) == 0 && length(helm_release.otel) == 0
    error_message = "telemetry_destination = none installs no collector"
  }

  assert {
    condition     = length(kubernetes_network_policy_v1.telemetry_default_deny) == 0 && length(kubernetes_network_policy_v1.prometheus_ingress) == 0 && length(kubernetes_network_policy_v1.loki_ingress) == 0
    error_message = "no telemetry namespace, no telemetry policy"
  }
}

run "telemetry_in_cluster" {
  command = plan

  variables {
    telemetry_destination = "in_cluster"
  }

  assert {
    condition = (
      length(helm_release.otel) == 1 && length(helm_release.prometheus) == 1 &&
      length(helm_release.loki) == 1 && length(helm_release.grafana) == 1
    )
    error_message = "in_cluster installs the collector, Prometheus, Loki and Grafana"
  }

  assert {
    condition     = kubernetes_namespace_v1.telemetry[0].metadata[0].name == "qod-telemetry"
    error_message = "telemetry runs in <namespace>-telemetry"
  }

  assert {
    condition     = yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters.prometheus_remote_write.endpoint == "http://qod-prometheus-server.qod-telemetry.svc/api/v1/write"
    error_message = "metrics go to the in-cluster Prometheus"
  }

  assert {
    condition     = yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters["otlp_http/logs"].logs_endpoint == "http://qod-loki.qod-telemetry.svc:3100/otlp/v1/logs"
    error_message = "logs go to the in-cluster Loki over OTLP"
  }

  assert {
    condition     = yamldecode(helm_release.otel[0].values[0]).alternateConfig.receivers.file_log.include == ["/var/log/pods/qod_*/*/*.log"]
    error_message = "the collector reads the QoD namespace's logs only"
  }

  assert {
    condition     = length(yamldecode(helm_release.qod.values[0]).networkPolicy.ingressFrom) == 2
    error_message = "the collector is admitted to scrape the managers"
  }

  assert {
    condition     = yamldecode(helm_release.otel[0].values[0]).alternateConfig.processors["filter/qod_pods"].metrics.metric == ["resource.attributes[\"k8s.namespace.name\"] != \"qod\""]
    error_message = "kubelet stats outside the QoD namespace are dropped"
  }

  assert {
    condition = (
      contains(yamldecode(helm_release.otel[0].values[0]).alternateConfig.service.pipelines.metrics.processors, "filter/qod_pods") &&
      !contains(yamldecode(helm_release.otel[0].values[0]).alternateConfig.service.pipelines["metrics/qod"].processors, "filter/qod_pods") &&
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.service.pipelines["metrics/qod"].receivers == ["prometheus"]
    )
    error_message = "the namespace filter applies to kubelet stats only, never to QoD's own metrics"
  }

  assert {
    condition     = yamldecode(helm_release.otel[0].values[0]).alternateConfig.receivers.prometheus.config.scrape_configs[0].kubernetes_sd_configs[0].selectors[0].field == "spec.nodeName=$${env:K8S_NODE_NAME}"
    error_message = "each agent scrapes the managers on its own node only"
  }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).networkPolicy.ingressFrom[1].namespaceSelector.matchLabels["kubernetes.io/metadata.name"] == "qod-telemetry" && yamldecode(helm_release.qod.values[0]).networkPolicy.ingressFrom[1].podSelector.matchLabels["app.kubernetes.io/name"] == "opentelemetry-collector"
    error_message = "the second chart ingress peer is the collector in the telemetry namespace"
  }

  assert {
    condition = (
      kubernetes_network_policy_v1.telemetry_default_deny[0].metadata[0].namespace == "qod-telemetry" &&
      length(kubernetes_network_policy_v1.telemetry_default_deny[0].spec[0].ingress) == 0 &&
      kubernetes_network_policy_v1.telemetry_default_deny[0].spec[0].policy_types == tolist(["Ingress"]) &&
      length(coalesce(kubernetes_network_policy_v1.telemetry_default_deny[0].spec[0].pod_selector[0].match_labels, {})) == 0
    )
    error_message = "every pod of the telemetry namespace (Grafana and the collector included) admits nothing by default"
  }

  assert {
    condition = (
      [for p in kubernetes_network_policy_v1.prometheus_ingress[0].spec[0].ingress[0].ports : p.port] == ["9090"] &&
      kubernetes_network_policy_v1.prometheus_ingress[0].spec[0].pod_selector[0].match_labels == tomap({ "app.kubernetes.io/name" = "prometheus", "app.kubernetes.io/instance" = "qod-prometheus", "app.kubernetes.io/component" = "server" })
    )
    error_message = "the Prometheus policy selects the Prometheus server and opens 9090 only"
  }

  assert {
    condition = (
      length(kubernetes_network_policy_v1.prometheus_ingress[0].spec[0].ingress) == 1 &&
      [for f in kubernetes_network_policy_v1.prometheus_ingress[0].spec[0].ingress[0].from : f.pod_selector[0].match_labels["app.kubernetes.io/instance"]] == ["qod-otel", "qod-grafana"] &&
      alltrue([for f in kubernetes_network_policy_v1.prometheus_ingress[0].spec[0].ingress[0].from : length(f.namespace_selector) == 0 && length(f.ip_block) == 0])
    )
    error_message = "Prometheus admits the collector and Grafana of its own namespace only"
  }

  assert {
    condition = (
      [for p in kubernetes_network_policy_v1.loki_ingress[0].spec[0].ingress[0].ports : p.port] == ["3100"] &&
      [for f in kubernetes_network_policy_v1.loki_ingress[0].spec[0].ingress[0].from : f.pod_selector[0].match_labels["app.kubernetes.io/instance"]] == ["qod-otel", "qod-grafana"] &&
      alltrue([for f in kubernetes_network_policy_v1.loki_ingress[0].spec[0].ingress[0].from : length(f.namespace_selector) == 0 && length(f.ip_block) == 0])
    )
    error_message = "Loki admits the collector and Grafana of its own namespace on 3100 only"
  }

  assert {
    condition = (
      length(kubernetes_network_policy_v1.loki_ingress[0].spec[0].ingress) == 2 &&
      kubernetes_network_policy_v1.loki_ingress[0].spec[0].ingress[1].from[0].pod_selector[0].match_labels == tomap({ "app.kubernetes.io/name" = "loki", "app.kubernetes.io/instance" = "qod-loki" }) &&
      length(kubernetes_network_policy_v1.loki_ingress[0].spec[0].ingress[1].from) == 1
    )
    error_message = "the only other Loki peer is Loki itself (memberlist, gRPC)"
  }
}

run "telemetry_otlp" {
  command = plan

  variables {
    telemetry_destination  = "otlp"
    telemetry_otlp         = { endpoint = "https://otlp.example.com" }
    telemetry_otlp_headers = { Authorization = "Bearer token-for-tests" }
  }

  assert {
    condition     = length(helm_release.prometheus) == 0 && length(helm_release.loki) == 0 && length(helm_release.grafana) == 0
    error_message = "otlp installs the collector only"
  }

  assert {
    condition     = length(kubernetes_network_policy_v1.telemetry_default_deny) == 1 && length(kubernetes_network_policy_v1.prometheus_ingress) == 0 && length(kubernetes_network_policy_v1.loki_ingress) == 0
    error_message = "with otlp the collector's namespace admits nothing"
  }

  assert {
    condition     = yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters.otlp_http.headers.Authorization == "$${env:OTLP_HEADER_0}"
    error_message = "header values reach the collector as environment variables"
  }

  assert {
    condition     = !strcontains(helm_release.otel[0].values[0], "token-for-tests") && length(kubernetes_secret_v1.telemetry_auth) == 1
    error_message = "the token lives in a Secret, never in Helm values"
  }
}

run "telemetry_remote_write" {
  command = plan

  variables {
    telemetry_destination           = "remote_write"
    telemetry_remote_write          = { url = "https://prom.example.com/api/prom/push", username = "123", loki_url = "https://logs.example.com", loki_username = "456" }
    telemetry_remote_write_password = "rw-password-for-tests"
    telemetry_loki_password         = "loki-password-for-tests"
  }

  assert {
    condition     = yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters.prometheus_remote_write.auth.authenticator == "basic_auth/metrics"
    error_message = "remote_write authenticates with basic auth"
  }

  assert {
    condition     = yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters["otlp_http/logs"].logs_endpoint == "https://logs.example.com/otlp/v1/logs"
    error_message = "logs go to the Loki OTLP endpoint"
  }

  assert {
    condition = (
      !strcontains(helm_release.otel[0].values[0], "rw-password-for-tests") &&
      !strcontains(helm_release.otel[0].values[0], "loki-password-for-tests")
    )
    error_message = "passwords never appear in Helm values"
  }

  assert {
    condition     = yamldecode(helm_release.otel[0].values[0]).alternateConfig.extensions["basic_auth/metrics"].client_auth.password == "$${env:RW_PASSWORD}" && contains(yamldecode(helm_release.otel[0].values[0]).alternateConfig.service.extensions, "basic_auth/logs")
    error_message = "basic auth reads its passwords from the environment and both authenticators are enabled"
  }
}

run "outputs_carry_no_secret" {
  command = plan

  variables {
    telemetry_destination = "in_cluster"
  }

  assert {
    condition     = output.admin_password_command == "kubectl -n qod get secret qod-admin -o jsonpath='{.data.password}' | base64 -d"
    error_message = "the admin password is read with kubectl, never output"
  }

  assert {
    condition     = output.admin_ui_command == "kubectl -n qod port-forward svc/qod-quack-on-demand 20900:20900"
    error_message = "the admin UI is reached through a port-forward"
  }

  assert {
    condition     = output.grafana_command == "kubectl -n qod-telemetry port-forward svc/qod-grafana 3000:80"
    error_message = "Grafana is reached through a port-forward"
  }
}

# --- Storage: Azure, keyless S3, S3 Express -----------------------------------

# The scheme validation passes gs:// on, so this fails on the gs:// one alone,
# the one with the S3 recipe.
run "refuses_gs" {
  command = plan
  variables { data_path = "gs://qod-test/qod" }
  expect_failures = [var.data_path]
}

run "refuses_gs_in_any_case" {
  command = plan
  variables { data_path = "GS://qod-test/qod" }
  expect_failures = [var.data_path]
}

run "refuses_an_unknown_scheme" {
  command = plan
  variables { data_path = "file:///data/qod" }
  expect_failures = [var.data_path]
}

run "s3_path_needs_s3" {
  command = plan

  variables {
    s3            = null
    s3_access_key = ""
    s3_secret_key = ""
  }

  expect_failures = [terraform_data.inputs]
}

run "azure_path_needs_azure" {
  command = plan
  variables { data_path = "az://ducklake/qod/" }
  expect_failures = [terraform_data.inputs]
}

run "s3_and_azure_are_exclusive" {
  command = plan

  # No keys, so the azure-has-no-s3-keys precondition holds and only the
  # exclusivity one fails.
  variables {
    azure         = { account_name = "qodducklake", client_id = "00000000-0000-0000-0000-000000000001" }
    s3_access_key = ""
    s3_secret_key = ""
  }

  expect_failures = [terraform_data.inputs]
}

# Exactly one of s3 and azure is set, so only the s3:// path's own
# precondition fails.
run "s3_path_with_azure_needs_s3" {
  command = plan

  variables {
    s3            = null
    azure         = { account_name = "qodducklake", client_id = "00000000-0000-0000-0000-000000000001" }
    s3_access_key = ""
    s3_secret_key = ""
  }

  expect_failures = [terraform_data.inputs]
}

run "rejects_a_bad_azure_account" {
  command = plan

  variables {
    data_path = "az://ducklake/qod/"
    s3        = null
    azure     = { account_name = "Qod-Lake", client_id = "00000000-0000-0000-0000-000000000001" }
  }

  expect_failures = [var.azure]
}

run "azure_has_no_s3_keys" {
  command = plan

  variables {
    data_path = "az://ducklake/qod/"
    s3        = null
    azure     = { account_name = "qodducklake", client_id = "00000000-0000-0000-0000-000000000001" }
  }

  expect_failures = [terraform_data.inputs]
}

run "azure_workload_identity" {
  command = plan

  variables {
    data_path     = "az://ducklake/qod/"
    s3            = null
    s3_access_key = ""
    s3_secret_key = ""
    azure         = { account_name = "qodducklake", client_id = "00000000-0000-0000-0000-000000000001" }
  }

  assert {
    condition = yamldecode(helm_release.qod.values[0]).azure == {
      accountName      = "qodducklake"
      credentialChain  = "workload_identity"
      workloadIdentity = { enabled = true }
    }
    error_message = "an Azure data path signs through the Workload Identity credential chain"
  }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).serviceAccount.annotations["azure.workload.identity/client-id"] == "00000000-0000-0000-0000-000000000001"
    error_message = "the QoD service account, which query pods share, carries the identity's client id"
  }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).s3 == { accessKey = "", secretKey = "" } && length(kubernetes_secret_v1.s3) == 0
    error_message = "no S3 settings or Secret with Azure, and the chart's demo keys are overridden"
  }

  assert {
    condition     = !can(yamldecode(helm_release.qod.values[0]).env)
    error_message = "no S3 env with Azure"
  }
}

run "azure_keeps_other_annotations" {
  command = plan

  variables {
    data_path                   = "abfss://ducklake@qodducklake.dfs.core.windows.net/qod/"
    s3                          = null
    s3_access_key               = ""
    s3_secret_key               = ""
    azure                       = { account_name = "qodducklake", client_id = "00000000-0000-0000-0000-000000000001" }
    service_account_annotations = { "example.com/owner" = "data" }
  }

  assert {
    condition     = length(yamldecode(helm_release.qod.values[0]).serviceAccount.annotations) == 2
    error_message = "the client-id annotation is added to service_account_annotations, not instead of them"
  }
}

run "keyless_s3_reaches_the_query_pods" {
  command = plan

  variables {
    s3_access_key = ""
    s3_secret_key = ""
    s3            = { endpoint = "https://s3.eu-west-3.amazonaws.com", region = "eu-west-3" }
  }

  assert {
    condition = yamldecode(helm_release.qod.values[0]).env == {
      QOD_S3_ENDPOINT  = "https://s3.eu-west-3.amazonaws.com"
      QOD_S3_REGION    = "eu-west-3"
      QOD_S3_URL_STYLE = "vhost"
      QOD_S3_USE_SSL   = "true"
    }
    error_message = "without keys the chart renders no QOD_S3_*: the module sets them as manager env, which the manager forwards to query pods"
  }
}

run "static_keys_set_no_s3_env" {
  command = plan

  assert {
    condition     = !can(yamldecode(helm_release.qod.values[0]).env)
    error_message = "with keys the chart's own QOD_S3_* apply: no env override"
  }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).s3.useSsl == false
    error_message = "s3.useSsl stays a boolean, so existing releases see no change"
  }
}

run "s3_express_keyless" {
  command = plan

  variables {
    data_path     = "s3://qod-express--euw3-az1--x-s3/qod/"
    s3            = { endpoint = "s3express-euw3-az1.eu-west-3.amazonaws.com", region = "eu-west-3", url_style = "vhost" }
    s3_access_key = ""
    s3_secret_key = ""
  }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).env.QOD_S3_ENDPOINT == "s3express-euw3-az1.eu-west-3.amazonaws.com" && yamldecode(helm_release.qod.values[0]).env.QOD_S3_URL_STYLE == "vhost"
    error_message = "the zonal endpoint and vhost style reach the query pods"
  }
}

run "s3_express_needs_vhost" {
  command = plan

  variables {
    data_path = "s3://qod-express--euw3-az1--x-s3/qod/"
    s3        = { endpoint = "s3express-euw3-az1.eu-west-3.amazonaws.com", region = "eu-west-3", url_style = "path" }
  }

  expect_failures = [terraform_data.inputs]
}

run "s3_express_needs_a_trailing_slash" {
  command = plan

  variables {
    data_path = "s3://qod-express--euw3-az1--x-s3/qod"
    s3        = { endpoint = "s3express-euw3-az1.eu-west-3.amazonaws.com", region = "eu-west-3" }
  }

  expect_failures = [terraform_data.inputs]
}

run "manager_env_reaches_the_managers" {
  command = plan

  variables {
    s3_access_key = ""
    s3_secret_key = ""
    manager_env   = { PG_ADMIN_DB = "defaultdb" }
  }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).env.PG_ADMIN_DB == "defaultdb" && yamldecode(helm_release.qod.values[0]).env.QOD_S3_ENDPOINT == "http://s3.example.internal:8333"
    error_message = "manager_env lands in the chart's env, next to the keyless S3 settings"
  }
}

run "manager_env_alone" {
  command = plan
  variables { manager_env = { PG_ADMIN_DB = "defaultdb" } }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).env == { PG_ADMIN_DB = "defaultdb" }
    error_message = "with static keys, env holds manager_env only"
  }
}

run "manager_env_refuses_chart_keys" {
  command = plan
  variables { manager_env = { QOD_POD_IP = "192.0.2.1" } }
  expect_failures = [var.manager_env]
}

run "manager_env_refuses_a_module_setting" {
  command = plan
  variables { manager_env = { QOD_PG_HOST = "pg.other.internal" } }
  expect_failures = [var.manager_env]
}

run "manager_env_refuses_the_quack_port" {
  command = plan
  variables { manager_env = { QOD_K8S_QUACK_PORT = "9090" } }
  expect_failures = [var.manager_env]
}

run "manager_env_refuses_the_pod_label" {
  command = plan
  variables { manager_env = { QOD_K8S_POD_LABEL = "app=qod-node" } }
  expect_failures = [var.manager_env]
}

run "manager_env_refuses_run_as_user" {
  command = plan
  variables { manager_env = { QOD_K8S_RUN_AS_USER = "0" } }
  expect_failures = [var.manager_env]
}

run "manager_env_refuses_qod_k8s_service_type" {
  command = plan
  variables { manager_env = { QOD_K8S_SERVICE_TYPE = "x" } }
  expect_failures = [var.manager_env]
}

run "manager_env_refuses_qod_pod_template_enabled" {
  command = plan
  variables { manager_env = { QOD_POD_TEMPLATE_ENABLED = "x" } }
  expect_failures = [var.manager_env]
}

run "manager_env_refuses_qod_azure_connection_string" {
  command = plan
  variables { manager_env = { QOD_AZURE_CONNECTION_STRING = "x" } }
  expect_failures = [var.manager_env]
}

run "manager_env_refuses_qod_gcs_key_id" {
  command = plan
  variables { manager_env = { QOD_GCS_KEY_ID = "x" } }
  expect_failures = [var.manager_env]
}

run "manager_env_refuses_qod_gcs_secret" {
  command = plan
  variables { manager_env = { QOD_GCS_SECRET = "x" } }
  expect_failures = [var.manager_env]
}

run "manager_env_refuses_proxy_port" {
  command = plan
  variables { manager_env = { PROXY_PORT = "x" } }
  expect_failures = [var.manager_env]
}

run "manager_env_refuses_proxy_host" {
  command = plan
  variables { manager_env = { PROXY_HOST = "x" } }
  expect_failures = [var.manager_env]
}

run "manager_env_refuses_qod_quack_port" {
  command = plan
  variables { manager_env = { QOD_QUACK_PORT = "x" } }
  expect_failures = [var.manager_env]
}

run "manager_env_refuses_qod_quack_host" {
  command = plan
  variables { manager_env = { QOD_QUACK_HOST = "x" } }
  expect_failures = [var.manager_env]
}

run "manager_env_refuses_qod_on_demand_port" {
  command = plan
  variables { manager_env = { QOD_ON_DEMAND_PORT = "x" } }
  expect_failures = [var.manager_env]
}

run "manager_env_refuses_qod_on_demand_host" {
  command = plan
  variables { manager_env = { QOD_ON_DEMAND_HOST = "x" } }
  expect_failures = [var.manager_env]
}

run "manager_env_refuses_qod_pg_embedded" {
  command = plan
  variables { manager_env = { QOD_PG_EMBEDDED = "x" } }
  expect_failures = [var.manager_env]
}

run "manager_env_refuses_qod_pg_embedded_port" {
  command = plan
  variables { manager_env = { QOD_PG_EMBEDDED_PORT = "x" } }
  expect_failures = [var.manager_env]
}

run "manager_env_refuses_qod_pg_embedded_data_dir" {
  command = plan
  variables { manager_env = { QOD_PG_EMBEDDED_DATA_DIR = "x" } }
  expect_failures = [var.manager_env]
}

run "manager_env_refuses_qod_config_file" {
  command = plan
  variables { manager_env = { QOD_CONFIG_FILE = "x" } }
  expect_failures = [var.manager_env]
}

run "manager_env_refuses_a_secret_name" {
  command = plan
  variables { manager_env = { My_Db_PassWord = "x" } }
  expect_failures = [var.manager_env]
}

run "manager_env_allows_a_startup_timeout" {
  command = plan
  variables { manager_env = { QOD_K8S_STARTUP_TIMEOUT_SEC = "120", JAVA_OPTS = "-Xmx1g" } }
}

run "manager_env_refuses_a_bad_name" {
  command = plan
  variables { manager_env = { "PG-ADMIN-DB" = "defaultdb" } }
  expect_failures = [var.manager_env]
}

run "manager_env_keeps_java_opts_free" {
  command = plan
  variables { manager_env = { JAVA_OPTS = "-XX:MaxRAMPercentage=60" } }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).env.JAVA_OPTS == "-XX:MaxRAMPercentage=60"
    error_message = "JAVA_OPTS, which the chart lets env replace, is allowed"
  }
}

run "manager_env_refuses_s3_keys" {
  command = plan
  variables { manager_env = { QOD_S3_ENDPOINT = "https://s3.example.com" } }
  expect_failures = [var.manager_env]
}

# --- Network policy: PostgreSQL CIDR, object store CIDRs -----------------------

run "postgres_cidr" {
  command = plan
  variables { postgres = { host = "192.0.2.4", user = "qod", cidr = "192.0.2.0/24" } }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).networkPolicy.postgres == { port = 5432, cidr = "192.0.2.0/24" }
    error_message = "postgres.cidr narrows the chart's PostgreSQL egress for managers and query pods"
  }
}

run "postgres_without_cidr" {
  command = plan

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).networkPolicy.postgres == { port = 5432 }
    error_message = "without postgres.cidr the chart keeps the port open to every address"
  }

  assert {
    condition     = !can(yamldecode(helm_release.qod.values[0]).networkPolicy.objectStore)
    error_message = "without object_store_cidrs the chart's default (443 everywhere) stays"
  }
}

run "rejects_a_bad_postgres_cidr" {
  command = plan
  variables { postgres = { host = "192.0.2.4", user = "qod", cidr = "192.0.2.4" } }
  expect_failures = [var.postgres]
}

run "object_store_cidrs" {
  command = plan
  variables { object_store_cidrs = ["198.51.100.0/24", "203.0.113.0/24"] }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).networkPolicy.objectStore.cidrs == ["198.51.100.0/24", "203.0.113.0/24"]
    error_message = "object_store_cidrs narrows the query pods' 443 egress"
  }
}

run "rejects_a_bad_object_store_cidr" {
  command = plan
  variables { object_store_cidrs = ["198.51.100.1"] }
  expect_failures = [var.object_store_cidrs]
}

# --- CIDRs unknown at plan --------------------------------------------------------

# Cloud stacks pass kube_api.cidrs and postgres.cidr that are known only after
# apply. The harness calls the module with such values: the plan must succeed.
run "plans_with_unknown_cidrs" {
  command = plan

  module {
    source = "./tests/unknown-cidr"
  }

  assert {
    condition     = output.namespace == "qod"
    error_message = "the module plans with unknown CIDRs"
  }
}

# --- Service accounts -------------------------------------------------------------

run "service_accounts" {
  command = plan

  variables {
    telemetry_destination = "in_cluster"
  }

  assert {
    condition     = output.service_account == { namespace = "qod", name = "qod-quack-on-demand" }
    error_message = "the managers' service account, which query pods share, is the chart's fullname"
  }

  assert {
    condition     = output.collector_service_account == { namespace = "qod-telemetry", name = "qod-otel-opentelemetry-collector" }
    error_message = "the collector's service account is the collector chart's fullname in the telemetry namespace"
  }

  assert {
    condition     = yamldecode(helm_release.otel[0].values[0]).serviceAccount == { create = true, annotations = {} } && yamldecode(helm_release.otel[0].values[0]).podLabels == {}
    error_message = "without identity inputs, the collector's service account and pod labels keep the chart's defaults"
  }
}

run "no_collector_service_account_without_telemetry" {
  command = plan

  assert {
    condition     = output.collector_service_account == null
    error_message = "telemetry_destination = none installs no collector"
  }
}

run "collector_identity_inputs" {
  command = plan

  variables {
    telemetry_destination                 = "in_cluster"
    telemetry_service_account_annotations = { "iam.gke.io/gcp-service-account" = "qod-otel@qod-test.iam.gserviceaccount.com" }
    telemetry_pod_labels                  = { "example.com/team" = "data" }
  }

  assert {
    condition     = yamldecode(helm_release.otel[0].values[0]).serviceAccount.annotations == { "iam.gke.io/gcp-service-account" = "qod-otel@qod-test.iam.gserviceaccount.com" }
    error_message = "telemetry_service_account_annotations reach the collector's service account"
  }

  assert {
    condition     = yamldecode(helm_release.otel[0].values[0]).podLabels == { "example.com/team" = "data" }
    error_message = "telemetry_pod_labels reach the collector pods"
  }
}

# The stacks bind identities to these service accounts and feed the results
# back into the annotation inputs: the outputs must not wait for them.
run "service_accounts_known_at_plan" {
  command = plan

  module {
    source = "./tests/unknown-annotations"
  }

  assert {
    condition = (
      output.service_account == { namespace = "qod", name = "qod-quack-on-demand" } &&
      output.collector_service_account == { namespace = "qod-telemetry", name = "qod-otel-opentelemetry-collector" }
    )
    error_message = "both service account outputs are known at plan, whatever the annotations"
  }
}

# --- Telemetry: cloud destinations ------------------------------------------------

run "cloudwatch_needs_settings" {
  command = plan
  variables { telemetry_destination = "cloudwatch" }
  expect_failures = [terraform_data.inputs]
}

run "google_cloud_needs_settings" {
  command = plan
  variables { telemetry_destination = "google_cloud" }
  expect_failures = [terraform_data.inputs]
}

run "azure_monitor_needs_a_connection_string" {
  command = plan

  variables {
    telemetry_destination   = "azure_monitor"
    telemetry_azure_monitor = { metrics_ingestion_url = "https://qod-dce.westeurope-1.metrics.ingest.monitor.azure.com/dataCollectionRules/dcr-0/streams/Microsoft-PrometheusMetrics/api/v1/write?api-version=2023-04-24", client_id = "00000000-0000-0000-0000-000000000002" }
  }

  expect_failures = [terraform_data.inputs]
}

run "azure_monitor_needs_settings" {
  command = plan

  variables {
    telemetry_destination                    = "azure_monitor"
    telemetry_app_insights_connection_string = "InstrumentationKey=00000000-0000-0000-0000-000000000003;IngestionEndpoint=https://westeurope-5.in.applicationinsights.azure.com/"
  }

  expect_failures = [terraform_data.inputs]
}

run "ldp_needs_its_token" {
  command = plan

  variables {
    telemetry_destination = "ovh"
    telemetry_ldp         = { host = "gra1.logs.ovh.com" }
  }

  expect_failures = [terraform_data.inputs]
}

run "ldp_is_for_ovh_only" {
  command = plan

  variables {
    telemetry_destination = "in_cluster"
    telemetry_ldp         = { host = "gra1.logs.ovh.com" }
    telemetry_ldp_token   = "ldp-token-for-tests"
  }

  expect_failures = [terraform_data.inputs]
}

run "rejects_a_bad_cloudwatch_region" {
  command = plan

  variables {
    telemetry_destination = "cloudwatch"
    telemetry_cloudwatch  = { region = "Paris" }
  }

  expect_failures = [var.telemetry_cloudwatch]
}

run "telemetry_cloudwatch" {
  command = plan

  variables {
    telemetry_destination = "cloudwatch"
    telemetry_cloudwatch  = { region = "eu-west-3" }
  }

  assert {
    condition     = length(helm_release.otel) == 1 && length(helm_release.prometheus) == 0 && length(helm_release.loki) == 0 && length(helm_release.grafana) == 0
    error_message = "cloudwatch installs the collector only"
  }

  assert {
    condition = alltrue([for e in ["awsemf/qod", "awsemf/kubelet"] : (
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters[e].region == "eu-west-3" &&
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters[e].namespace == "QoD" &&
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters[e].log_group_name == "/qod/qod/metrics" &&
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters[e].dimension_rollup_option == "NoDimensionRollup"
    )])
    error_message = "metrics go to CloudWatch as EMF, namespace QoD, in <log_group>/metrics, with no rolled-up copies"
  }

  assert {
    condition = (
      length(yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters["awsemf/qod"].metric_declarations) == 9 &&
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters["awsemf/qod"].metric_declarations[0] == { dimensions = [["tenant", "pool", "status"]], metric_name_selectors = ["^statements"] } &&
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters["awsemf/kubelet"].metric_declarations == [{ dimensions = [["k8s.namespace.name", "k8s.pod.name"]], metric_name_selectors = ["^k8s[.]pod[.](cpu[.]usage|memory[.]working_set)$"] }] &&
      !strcontains(jsonencode(yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters["awsemf/qod"].metric_declarations), "node_id")
    )
    error_message = "metric_declarations allow a fixed list of series, each with its own dimensions, never the per-node id"
  }

  assert {
    condition = (
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.service.pipelines.metrics.processors == ["memory_limiter", "filter/qod_pods", "filter/cloudwatch", "batch"] &&
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.service.pipelines["metrics/qod"].processors == ["memory_limiter", "filter/cloudwatch", "batch"] &&
      startswith(yamldecode(helm_release.otel[0].values[0]).alternateConfig.processors["filter/cloudwatch"].metrics.metric[0], "not IsMatch(name, \"^statements|^statement_duration|") &&
      strcontains(yamldecode(helm_release.otel[0].values[0]).alternateConfig.processors["filter/cloudwatch"].metrics.metric[0], "|^k8s[.]pod[.](cpu[.]usage|memory[.]working_set)$\")")
    )
    error_message = "series outside the allow-list are dropped before awsemf in both pipelines, so they write no EMF log event either"
  }

  assert {
    condition     = yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters.awscloudwatchlogs.log_group_name == "/qod/qod" && yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters.awscloudwatchlogs.log_stream_name == "{PodName}"
    error_message = "logs go to /qod/<namespace>, one stream per pod"
  }

  assert {
    condition = (
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.service.pipelines["metrics/qod"].exporters == ["awsemf/qod"] &&
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.service.pipelines.metrics.exporters == ["awsemf/kubelet"] &&
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.service.pipelines.logs.exporters == ["awscloudwatchlogs"]
    )
    error_message = "QoD's metrics, kubelet stats and logs all reach CloudWatch"
  }

  assert {
    condition     = length(kubernetes_secret_v1.telemetry_auth) == 0 && length(yamldecode(helm_release.otel[0].values[0]).extraEnvsFrom) == 0
    error_message = "the collector signs with its pod identity: no Secret"
  }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).metrics.sink == "prometheus"
    error_message = "QoD keeps its prometheus sink; the collector scrapes it"
  }
}

run "telemetry_cloudwatch_log_group" {
  command = plan

  variables {
    telemetry_destination = "cloudwatch"
    telemetry_cloudwatch  = { region = "eu-west-3", log_group = "/eks/qod-prod", metrics_namespace = "QoD/prod" }
  }

  assert {
    condition = (
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters.awscloudwatchlogs.log_group_name == "/eks/qod-prod" &&
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters["awsemf/qod"].log_group_name == "/eks/qod-prod/metrics" &&
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters["awsemf/kubelet"].namespace == "QoD/prod"
    )
    error_message = "log_group and metrics_namespace override the defaults"
  }
}

run "telemetry_google_cloud" {
  command = plan

  variables {
    telemetry_destination  = "google_cloud"
    telemetry_google_cloud = { project_id = "qod-test" }
  }

  assert {
    condition     = length(helm_release.otel) == 1 && length(helm_release.prometheus) == 0 && length(helm_release.loki) == 0 && length(helm_release.grafana) == 0
    error_message = "google_cloud installs the collector only"
  }

  assert {
    condition = (
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters.googlemanagedprometheus.project == "qod-test" &&
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters.googlecloud.project == "qod-test" &&
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters.googlecloud.log.default_log_name == "qod"
    )
    error_message = "metrics go to Managed Prometheus and logs to Cloud Logging, in the given project"
  }

  assert {
    condition = (
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.service.pipelines["metrics/qod"].processors == ["memory_limiter", "resource_detection/gcp", "batch"] &&
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.service.pipelines.logs.processors == ["memory_limiter", "resource_detection/gcp", "batch"] &&
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.processors["resource_detection/gcp"].detectors == ["gcp"]
    )
    error_message = "every pipeline detects the GKE location and cluster"
  }

  assert {
    condition     = yamldecode(helm_release.otel[0].values[0]).alternateConfig.service.pipelines.logs.exporters == ["googlecloud"] && yamldecode(helm_release.otel[0].values[0]).alternateConfig.service.pipelines.metrics.exporters == ["googlemanagedprometheus"]
    error_message = "the pipelines end in the Google exporters"
  }

  assert {
    condition     = length(kubernetes_secret_v1.telemetry_auth) == 0
    error_message = "the collector signs with Workload Identity: no Secret"
  }
}

run "telemetry_azure_monitor" {
  command = plan

  variables {
    telemetry_destination                    = "azure_monitor"
    telemetry_azure_monitor                  = { metrics_ingestion_url = "https://qod-dce.westeurope-1.metrics.ingest.monitor.azure.com/dataCollectionRules/dcr-0/streams/Microsoft-PrometheusMetrics/api/v1/write?api-version=2023-04-24", client_id = "00000000-0000-0000-0000-000000000002" }
    telemetry_app_insights_connection_string = "InstrumentationKey=00000000-0000-0000-0000-000000000003;IngestionEndpoint=https://westeurope-5.in.applicationinsights.azure.com/"
  }

  assert {
    condition     = length(helm_release.otel) == 1 && length(helm_release.prometheus) == 0 && length(helm_release.loki) == 0 && length(helm_release.grafana) == 0
    error_message = "azure_monitor installs the collector only"
  }

  assert {
    condition = (
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters.prometheus_remote_write.auth.authenticator == "azure_auth" &&
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters.azure_monitor.auth.authenticator == "azure_auth" &&
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.extensions.azure_auth.scopes == ["https://monitor.azure.com/.default"] &&
      contains(yamldecode(helm_release.otel[0].values[0]).alternateConfig.service.extensions, "azure_auth")
    )
    error_message = "both exporters sign with the azure_auth extension, scope monitor.azure.com"
  }

  assert {
    condition     = yamldecode(helm_release.otel[0].values[0]).alternateConfig.extensions.azure_auth.workload_identity.federated_token_file == "$${env:AZURE_FEDERATED_TOKEN_FILE}"
    error_message = "azure_auth reads the Workload Identity webhook's environment"
  }

  assert {
    condition = (
      yamldecode(helm_release.otel[0].values[0]).serviceAccount.annotations["azure.workload.identity/client-id"] == "00000000-0000-0000-0000-000000000002" &&
      yamldecode(helm_release.otel[0].values[0]).podLabels["azure.workload.identity/use"] == "true"
    )
    error_message = "the collector's service account names the identity and its pods opt in to the webhook"
  }

  assert {
    condition     = !strcontains(jsonencode(yamldecode(helm_release.qod.values[0]).serviceAccount.annotations), "00000000-0000-0000-0000-000000000002")
    error_message = "the collector's identity stays off the managers' service account, which the query pods share"
  }

  assert {
    condition = (
      !strcontains(helm_release.otel[0].values[0], "00000000-0000-0000-0000-000000000003") &&
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters.azure_monitor.connection_string == "$${env:APPLICATIONINSIGHTS_CONNECTION_STRING}" &&
      length(kubernetes_secret_v1.telemetry_auth) == 1 &&
      yamldecode(helm_release.otel[0].values[0]).extraEnvsFrom[0].secretRef.name == "qod-telemetry-auth"
    )
    error_message = "the connection string lives in the telemetry Secret, never in Helm values"
  }

  assert {
    condition     = yamldecode(helm_release.otel[0].values[0]).alternateConfig.service.pipelines.logs.exporters == ["azure_monitor"] && yamldecode(helm_release.otel[0].values[0]).alternateConfig.service.pipelines["metrics/qod"].exporters == ["prometheus_remote_write"]
    error_message = "metrics go to the Azure Monitor workspace, logs to Application Insights"
  }
}

run "telemetry_ovh_without_ldp" {
  command = plan

  variables {
    telemetry_destination = "ovh"
  }

  assert {
    condition = (
      length(helm_release.prometheus) == 1 && length(helm_release.loki) == 1 && length(helm_release.grafana) == 1 &&
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters["otlp_http/logs"].logs_endpoint == "http://qod-loki.qod-telemetry.svc:3100/otlp/v1/logs" &&
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters.prometheus_remote_write.endpoint == "http://qod-prometheus-server.qod-telemetry.svc/api/v1/write"
    )
    error_message = "ovh without telemetry_ldp is in_cluster: Prometheus, Loki and Grafana"
  }

  assert {
    condition     = output.grafana_command == "kubectl -n qod-telemetry port-forward svc/qod-grafana 3000:80"
    error_message = "Grafana is reached through a port-forward"
  }
}

run "telemetry_ovh_ldp" {
  command = plan

  variables {
    telemetry_destination = "ovh"
    telemetry_ldp         = { host = "gra1.logs.ovh.com" }
    telemetry_ldp_token   = "ldp-token-for-tests"
  }

  assert {
    condition     = length(helm_release.prometheus) == 1 && length(helm_release.grafana) == 1 && length(helm_release.loki) == 0 && length(kubernetes_network_policy_v1.loki_ingress) == 0
    error_message = "with LDP, metrics stay in the cluster's Prometheus and Grafana, and no Loki is installed"
  }

  assert {
    condition = (
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters["syslog/ldp"] == { endpoint = "gra1.logs.ovh.com", port = 6514, network = "tcp", protocol = "rfc5424", tls = { insecure = false } } &&
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.service.pipelines.logs.exporters == ["syslog/ldp"] &&
      yamldecode(helm_release.otel[0].values[0]).alternateConfig.service.pipelines.logs.processors == ["memory_limiter", "transform/ldp", "batch"]
    )
    error_message = "logs go to LDP as RFC 5424 over TLS, shaped by transform/ldp"
  }

  assert {
    condition     = !can(yamldecode(helm_release.otel[0].values[0]).alternateConfig.exporters["otlp_http/logs"])
    error_message = "no Loki exporter with LDP"
  }

  assert {
    condition     = strcontains(yamldecode(helm_release.otel[0].values[0]).alternateConfig.processors["transform/ldp"].log_statements[0].statements[3], "$${env:LDP_TOKEN}")
    error_message = "the stream token reaches the structured data from the environment"
  }

  assert {
    condition     = !strcontains(helm_release.otel[0].values[0], "ldp-token-for-tests") && length(kubernetes_secret_v1.telemetry_auth) == 1
    error_message = "the LDP token lives in the telemetry Secret, never in Helm values"
  }

  assert {
    condition     = [for d in yamldecode(helm_release.grafana[0].values[0]).datasources["datasources.yaml"].datasources : d.uid] == ["prometheus-local"]
    error_message = "Grafana gets no Loki data source when there is no Loki"
  }

  assert {
    condition = (
      output.grafana_command == "kubectl -n qod-telemetry port-forward svc/qod-grafana 3000:80" &&
      output.grafana_password_command == "kubectl -n qod-telemetry get secret qod-grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d"
    )
    error_message = "with ovh and LDP, Grafana is still reached through a port-forward and its password read with kubectl"
  }
}
