mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "random" {}
mock_provider "tls" {}

variables {
  distribution = "k3s"
}

run "k3s_defaults" {
  command = plan

  assert {
    condition     = length(helm_release.cnpg_operator) == 1 && length(helm_release.postgres) == 1 && length(helm_release.seaweedfs) == 1
    error_message = "bundled PostgreSQL and SeaweedFS by default"
  }

  assert {
    condition     = yamldecode(helm_release.postgres[0].values[0]).cluster.instances == 1
    error_message = "k3s runs one PostgreSQL instance"
  }

  assert {
    condition     = yamldecode(helm_release.postgres[0].values[0]).cluster.storage.storageClass == "local-path"
    error_message = "k3s uses its local-path storage class"
  }

  assert {
    condition     = yamldecode(helm_release.seaweedfs[0].values[0]).volume.dataDirs[0].storageClass == "local-path"
    error_message = "standard tier: SeaweedFS volumes on the default class"
  }

  assert {
    condition     = yamldecode(helm_release.seaweedfs[0].values[0]).networkPolicy.enabled == true && yamldecode(helm_release.seaweedfs[0].values[0]).networkPolicy.extraIngress[0].ports[0].port == 8333 && yamldecode(helm_release.seaweedfs[0].values[0]).networkPolicy.extraIngress[0].from[0].namespaceSelector.matchLabels["kubernetes.io/metadata.name"] == "qod"
    error_message = "SeaweedFS admits the QoD namespace on the S3 port"
  }

  assert {
    condition     = kubernetes_network_policy_v1.postgres[0].spec[0].ingress[0].from[0].namespace_selector[0].match_labels["kubernetes.io/metadata.name"] == "qod" && kubernetes_network_policy_v1.postgres[0].spec[0].ingress[0].ports[0].port == "5432"
    error_message = "the PostgreSQL policy admits the QoD namespace on 5432"
  }

  assert {
    condition     = length(kubernetes_network_policy_v1.postgres[0].spec[0].ingress[0].from) == 2 && kubernetes_network_policy_v1.postgres[0].spec[0].ingress[0].from[1].ip_block[0].cidr == "10.42.0.0/16"
    error_message = "on k3s, the PostgreSQL policy also admits the k3s pod network on 5432 (a new query pod is admitted by namespace only after it has connected)"
  }

  assert {
    condition     = kubernetes_network_policy_v1.postgres[0].spec[0].ingress[1].from[0].namespace_selector[0].match_labels["kubernetes.io/metadata.name"] == "cnpg-system" && length(kubernetes_network_policy_v1.postgres[0].spec[0].ingress[1].ports) == 1 && kubernetes_network_policy_v1.postgres[0].spec[0].ingress[1].ports[0].port == "8000"
    error_message = "the operator namespace reaches port 8000 only"
  }

  assert {
    condition     = output.data_path == "s3://qod-ducklake/qod" && output.s3_endpoint == "http://qod-seaweedfs-s3.qod-data.svc:8333"
    error_message = "QoD writes to the bundled SeaweedFS bucket"
  }

  assert {
    condition     = output.postgres_host == "qod-pg-cluster-rw.qod-data.svc"
    error_message = "QoD uses the CloudNativePG read-write Service"
  }

  assert {
    condition     = output.namespace == "qod"
    error_message = "QoD goes to the qod namespace"
  }

  assert {
    condition     = yamldecode(helm_release.postgres[0].values[0]).cluster.roles[0].passwordSecret.name == "qod-postgres-owner"
    error_message = "the PostgreSQL password reaches CloudNativePG through a Secret"
  }
}

run "k3s_admits_servicelb" {
  command = plan

  assert {
    condition     = length(local.svclb_peers) == 1 && local.svclb_peers[0].pod_labels["svccontroller.k3s.cattle.io/svcnamespace"] == "qod"
    error_message = "k3s ServiceLB pods forward client traffic and must be admitted"
  }
}

run "k3s_nodeport_has_no_servicelb_peer" {
  command = plan
  variables { lb_service_type = "NodePort" }

  assert {
    condition     = length(local.svclb_peers) == 0
    error_message = "NodePort Services have no ServiceLB pods"
  }
}

# The endpoints data source declares "subset" as a nested block, which neither
# override_data nor mock_data can populate, so a mocked plan always sees no
# endpoints. The narrowing to endpoint addresses is exercised by the k3d smoke
# test; here the fallback is pinned: a valid CIDR and the k3s API port.
run "api_without_endpoints_falls_back" {
  command = plan

  assert {
    condition     = join(",", local.kube_api.cidrs) == "0.0.0.0/0" && contains(local.kube_api.ports, 6443) && contains(local.kube_api.ports, 443)
    error_message = "without endpoints, managers keep API egress on 443 and 6443"
  }
}

# The kubernetes Service's spec is an attribute, so override_data can set its
# ClusterIP. The endpoints still cannot be mocked (above), so kube_api keeps
# its fallback here; with endpoints it carries local.api_cidrs.
run "api_cidrs_hold_the_kubernetes_cluster_ip" {
  command = plan

  override_data {
    target = data.kubernetes_service_v1.api
    values = { spec = [{ cluster_ip = "10.43.0.1" }] }
  }

  assert {
    condition     = join(",", local.api_cidrs) == "10.43.0.1/32"
    error_message = "the kubernetes Service ClusterIP is an API destination: the Amazon VPC CNI agent filters before kube-proxy's DNAT"
  }

  assert {
    condition     = join(",", local.kube_api.cidrs) == "0.0.0.0/0" && contains(local.kube_api.ports, 6443) && contains(local.kube_api.ports, 443)
    error_message = "without endpoints, the ClusterIP alone does not replace the fallback"
  }
}

run "api_cidrs_hold_an_ipv6_cluster_ip" {
  command = plan

  override_data {
    target = data.kubernetes_service_v1.api
    values = { spec = [{ cluster_ip = "fd00:10:96::1" }] }
  }

  assert {
    condition     = join(",", local.api_cidrs) == "fd00:10:96::1/128"
    error_message = "an IPv6 ClusterIP becomes a /128"
  }
}

run "api_cidrs_skip_a_missing_cluster_ip" {
  command = plan

  override_data {
    target = data.kubernetes_service_v1.api
    values = { spec = [{ cluster_ip = "" }] }
  }

  assert {
    condition     = length(local.api_cidrs) == 0
    error_message = "no ClusterIP adds no CIDR"
  }
}

run "lb_snat_cidrs_must_be_cidrs" {
  command = plan
  variables { lb_snat_cidrs = ["192.0.2.9"] }
  expect_failures = [var.lb_snat_cidrs]
}

run "generic_needs_a_storage_class" {
  command = plan
  variables { distribution = "generic" }
  expect_failures = [terraform_data.inputs]
}

run "generic_defaults" {
  command = plan

  variables {
    distribution  = "generic"
    storage_class = "ceph-rbd"
  }

  assert {
    condition     = yamldecode(helm_release.postgres[0].values[0]).cluster.instances == 2
    error_message = "generic runs a primary and a standby"
  }

  assert {
    condition     = length(kubernetes_network_policy_v1.postgres[0].spec[0].ingress[0].from) == 1
    error_message = "on generic, PostgreSQL admits the QoD namespace only"
  }

  assert {
    condition     = yamldecode(helm_release.seaweedfs[0].values[0]).volume.replicas == 3 && yamldecode(helm_release.seaweedfs[0].values[0]).global.seaweedfs.enableReplication
    error_message = "generic replicates objects across 3 volume servers"
  }

  assert {
    condition     = yamldecode(helm_release.seaweedfs[0].values[0]).master.replicas == 3
    error_message = "generic runs 3 SeaweedFS masters"
  }

  assert {
    condition     = length(local.svclb_peers) == 0
    error_message = "no ServiceLB peer outside k3s"
  }
}

run "high_performance_needs_a_fast_class" {
  command = plan
  variables { object_storage_tier = "high_performance" }
  expect_failures = [terraform_data.inputs]
}

run "high_performance_uses_the_fast_class" {
  command = plan

  variables {
    object_storage_tier = "high_performance"
    fast_storage_class  = "nvme-local"
  }

  assert {
    condition     = yamldecode(helm_release.seaweedfs[0].values[0]).volume.dataDirs[0].storageClass == "nvme-local"
    error_message = "high_performance puts SeaweedFS volumes on fast_storage_class"
  }
}

run "external_services" {
  command = plan

  variables {
    postgres_mode              = "external"
    external_postgres          = { host = "pg.example.internal", user = "qod" }
    external_postgres_password = "pg-password-for-tests"
    object_store_mode          = "external"
    external_s3                = { endpoint = "https://s3.example.internal:9000", bucket = "lake" }
    external_s3_access_key     = "AKIATEST"
    external_s3_secret_key     = "secret-for-tests"
  }

  assert {
    condition     = length(helm_release.cnpg_operator) == 0 && length(helm_release.postgres) == 0 && length(helm_release.seaweedfs) == 0
    error_message = "external mode installs neither CloudNativePG nor SeaweedFS"
  }

  assert {
    condition     = output.data_path == "s3://lake/qod" && output.postgres_host == "pg.example.internal"
    error_message = "external coordinates reach the module"
  }

  assert {
    condition     = local.extra_egress[0].port == 9000
    error_message = "the external S3 port is opened to QoD pods"
  }
}

run "external_plain_http_s3_keeps_imds_closed" {
  command = plan

  variables {
    object_store_mode      = "external"
    external_s3            = { endpoint = "http://s3.example.internal", bucket = "lake", use_ssl = false }
    external_s3_access_key = "AKIATEST"
    external_s3_secret_key = "secret-for-tests"
  }

  assert {
    condition     = length(local.extra_egress) == 1 && local.extra_egress[0].port == 80
    error_message = "plain HTTP S3 without a port opens 80"
  }

  # A test cannot read the module's resources: the module's
  # port_only_extra_egress_keeps_imds_closed run checks that this port-only
  # entry renders as 0.0.0.0/0 except 169.254.169.254/32.
  assert {
    condition     = length(local.extra_egress[0].cidrs) + length(local.extra_egress[0].namespace_labels) + length(local.extra_egress[0].pod_labels) == 0
    error_message = "external S3 goes to the module as a port-only entry, which the module keeps off IMDS"
  }
}

run "external_postgres_needs_coordinates" {
  command = plan
  variables { postgres_mode = "external" }
  expect_failures = [terraform_data.inputs]
}

run "external_s3_needs_coordinates" {
  command = plan
  variables { object_store_mode = "external" }
  expect_failures = [terraform_data.inputs]
}

run "postgres_pod_cidrs_override" {
  command = plan
  variables { postgres_pod_cidrs = ["10.100.0.0/16"] }

  assert {
    condition     = length(kubernetes_network_policy_v1.postgres[0].spec[0].ingress[0].from) == 2 && kubernetes_network_policy_v1.postgres[0].spec[0].ingress[0].from[1].ip_block[0].cidr == "10.100.0.0/16"
    error_message = "postgres_pod_cidrs replaces the k3s default"
  }
}

run "postgres_pod_cidrs_must_be_cidrs" {
  command = plan
  variables { postgres_pod_cidrs = ["10.42.0.0"] }
  expect_failures = [var.postgres_pod_cidrs]
}

run "postgres_pod_cidrs_opt_out" {
  command = plan
  variables { postgres_pod_cidrs = [] }

  assert {
    condition     = length(kubernetes_network_policy_v1.postgres[0].spec[0].ingress[0].from) == 1
    error_message = "postgres_pod_cidrs = [] leaves the QoD namespace as the only 5432 peer on k3s"
  }
}
