mock_provider "google" {
  mock_data "google_project" {
    defaults = { number = "123456789012" }
  }
  mock_data "google_client_config" {
    defaults = { access_token = "test-token" }
  }
}

mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "random" {}
mock_provider "tls" {}
mock_provider "time" {}

variables {
  project       = "test-project"
  operator_cidr = "203.0.113.4/32"
}

run "cluster_defaults" {
  command = plan

  assert {
    condition     = google_container_cluster.this.name == "qod-gke" && google_container_cluster.this.location == "europe-west1-b"
    error_message = "a zonal cluster named after name_prefix, in <region>-b by default"
  }

  assert {
    condition     = google_container_cluster.this.datapath_provider == "ADVANCED_DATAPATH"
    error_message = "Dataplane V2 enforces the NetworkPolicies"
  }

  assert {
    condition     = google_container_cluster.this.workload_identity_config[0].workload_pool == "test-project.svc.id.goog"
    error_message = "Workload Identity on the project's pool"
  }

  assert {
    condition     = google_container_cluster.this.private_cluster_config[0].enable_private_nodes == true && google_container_cluster.this.private_cluster_config[0].enable_private_endpoint == false
    error_message = "private nodes; the public endpoint stays for Terraform and kubectl"
  }

  assert {
    condition     = google_container_cluster.this.control_plane_endpoints_config[0].ip_endpoints_config[0].enabled == true
    error_message = "direct IP access to the control plane is on, written out"
  }

  assert {
    condition     = toset([for b in google_container_cluster.this.master_authorized_networks_config[0].cidr_blocks : b.cidr_block]) == toset(["203.0.113.4/32"]) && google_container_cluster.this.master_authorized_networks_config[0].gcp_public_cidrs_access_enabled == false
    error_message = "only operator_cidr reaches the Kubernetes API by default"
  }

  assert {
    condition     = join(",", google_container_cluster.this.logging_config[0].enable_components) == "SYSTEM_COMPONENTS"
    error_message = "GKE ships its system logs only; the collector ships QoD's"
  }

  assert {
    condition     = google_container_cluster.this.ip_allocation_policy[0].cluster_secondary_range_name == "pods" && google_container_cluster.this.ip_allocation_policy[0].services_secondary_range_name == "services"
    error_message = "Pods and Services use the subnet's named secondary ranges"
  }

  assert {
    condition     = google_container_cluster.this.deletion_protection == true && google_container_cluster.this.release_channel[0].channel == "REGULAR"
    error_message = "deletion protection on, REGULAR channel, by default"
  }
}

run "node_pools" {
  command = plan

  assert {
    condition     = google_container_node_pool.system.node_config[0].workload_metadata_config[0].mode == "GKE_METADATA" && google_container_node_pool.query.node_config[0].workload_metadata_config[0].mode == "GKE_METADATA"
    error_message = "every pool runs the GKE metadata server: pods never see the node's identity"
  }

  assert {
    condition     = google_container_node_pool.system.node_count == 2 && google_container_node_pool.system.node_config[0].machine_type == "e2-standard-4" && length(google_container_node_pool.system.node_config[0].taint) == 0
    error_message = "two untainted e2-standard-4 system nodes"
  }

  assert {
    condition     = google_container_node_pool.query.node_count == 1 && google_container_node_pool.query.node_config[0].machine_type == "c3-standard-4-lssd" && google_container_node_pool.query.node_config[0].disk_type == "pd-balanced"
    error_message = "one c3-standard-4-lssd query node booting from pd-balanced"
  }

  assert {
    condition     = google_container_node_pool.query.node_config[0].ephemeral_storage_local_ssd_config[0].local_ssd_count == 1
    error_message = "the query node's ephemeral storage (container layers, emptyDir spill) is on its local SSD"
  }

  assert {
    condition     = google_container_node_pool.query.node_config[0].labels["qod.starlake.ai/pool"] == "query" && join(",", [for t in google_container_node_pool.query.node_config[0].taint : "${t.key}=${t.value}:${t.effect}"]) == "qod.starlake.ai/query=true:NO_SCHEDULE"
    error_message = "query nodes are labelled and tainted for QoD's pool placement"
  }

  assert {
    condition     = toset(google_container_node_pool.query.node_locations) == toset(["europe-west1-b"])
    error_message = "the query pool sits in the cluster zone (the Anywhere Cache zone)"
  }

  assert {
    condition     = local.query_placement.nodeSelector["qod.starlake.ai/pool"] == "query" && local.query_placement.tolerations[0].key == "qod.starlake.ai/query" && local.query_placement.tolerations[0].effect == "NoSchedule"
    error_message = "the placement QoD pools use matches the query pool's label and taint"
  }
}

run "c4_query_nodes_boot_from_hyperdisk" {
  command = plan

  variables {
    query_machine_type = "c4-highmem-8-lssd"
  }

  assert {
    condition     = google_container_node_pool.query.node_config[0].disk_type == "hyperdisk-balanced"
    error_message = "C4 boots only from Hyperdisk"
  }
}

run "network_for_gke" {
  command = plan

  assert {
    condition     = length(module.network.firewall_rule_ids) == 0
    error_message = "no VM firewall rule: GKE writes its own"
  }

  assert {
    condition     = length(module.network.nat_ids) == 1 && length(module.network.psa_connection_ids) == 1
    error_message = "Cloud NAT for the private nodes' image pulls, Private Service Access for Cloud SQL"
  }

  assert {
    condition     = length(module.network.subnet_secondary_ranges) == 2 && module.network.subnet_secondary_ranges["pods"] == "10.20.0.0/14" && module.network.subnet_secondary_ranges["services"] == "10.24.0.0/20"
    error_message = "the subnet declares the Pods and Services ranges"
  }
}

run "api_authorized_cidrs_are_added" {
  command = plan

  variables {
    api_authorized_cidrs = ["198.51.100.0/24", "203.0.113.4/32"]
  }

  assert {
    condition     = toset([for b in google_container_cluster.this.master_authorized_networks_config[0].cidr_blocks : b.cidr_block]) == toset(["203.0.113.4/32", "198.51.100.0/24"])
    error_message = "api_authorized_cidrs join operator_cidr, without duplicates"
  }
}

run "zone_outside_the_region_is_refused" {
  command = plan

  variables {
    zone = "europe-west4-a"
  }

  expect_failures = [terraform_data.inputs]
}

run "long_name_prefix_is_refused" {
  command = plan

  variables {
    name_prefix = "qod-gke-much-too-long-prefix"
  }

  expect_failures = [var.name_prefix]
}

run "query_nodes_without_local_ssd_are_refused" {
  command = plan

  variables {
    query_local_ssd_count = 0
  }

  expect_failures = [var.query_local_ssd_count]
}

run "unknown_tier_is_refused" {
  command = plan

  variables {
    object_storage_tier = "rapid"
  }

  expect_failures = [var.object_storage_tier]
}

run "other_clouds_telemetry_is_refused" {
  command = plan

  variables {
    telemetry_destination = "cloudwatch"
  }

  expect_failures = [var.telemetry_destination]
}

run "operator_cidr_must_be_a_cidr" {
  command = plan

  variables {
    operator_cidr = "my laptop"
  }

  expect_failures = [var.operator_cidr]
}

run "cache_ttl_below_a_day_is_refused" {
  command = plan

  variables {
    anywhere_cache_ttl = "3600s"
  }

  expect_failures = [var.anywhere_cache_ttl]
}

run "standard_storage_is_gcs_through_its_s3_api" {
  command = plan

  variables {
    bucket_name = "qod-test-bucket"
  }

  assert {
    condition     = local.data_path == "s3://qod-test-bucket/qod/"
    error_message = "s3://, not gs:// (the chart wires the HMAC key for s3:// paths only), ending in /"
  }

  assert {
    condition     = local.s3.endpoint == "storage.googleapis.com" && local.s3.region == "auto" && local.s3.url_style == "path" && local.s3.use_ssl == true
    error_message = "GCS's XML API: any region signs, path style"
  }

  assert {
    condition     = length(google_storage_anywhere_cache.query) == 0 && length(time_sleep.anywhere_cache_grace) == 0
    error_message = "standard tier: no cache"
  }
}

run "high_performance_adds_a_cache_in_the_query_zone" {
  command = plan

  variables {
    bucket_name         = "qod-test-bucket"
    object_storage_tier = "high_performance"
  }

  assert {
    condition     = google_storage_anywhere_cache.query[0].bucket == "qod-test-bucket" && google_storage_anywhere_cache.query[0].zone == "europe-west1-b" && google_storage_anywhere_cache.query[0].ttl == "86400s"
    error_message = "one Anywhere Cache on the bucket, in the cluster zone, 1-day TTL"
  }

  assert {
    condition     = toset(google_container_node_pool.query.node_locations) == toset([google_storage_anywhere_cache.query[0].zone])
    error_message = "the query pool is pinned to the cache zone"
  }

  assert {
    condition     = time_sleep.anywhere_cache_grace[0].destroy_duration == "4500s"
    error_message = "destroy waits out the disabled cache's grace period (65.5 minutes measured) before deleting the bucket"
  }
}

run "postgres_egress_is_the_instance_ip" {
  command = plan

  override_module {
    target = module.postgres
    outputs = {
      host          = "10.99.0.3"
      port          = 5432
      username      = "qod"
      password      = "a-test-postgres-password"
      instance_name = "qod-gke-pg-abc123"
    }
  }

  assert {
    condition     = local.postgres.cidr == "10.99.0.3/32" && local.postgres.host == "10.99.0.3" && local.postgres.user == "qod" && local.postgres.database == "qod"
    error_message = "the managers and query pods reach Cloud SQL's private IP on 5432, and nothing else on that port"
  }
}

run "google_cloud_telemetry_binds_the_collector_only" {
  command = plan

  assert {
    condition     = join(",", sort(keys(google_project_iam_member.collector))) == "roles/logging.logWriter,roles/monitoring.metricWriter"
    error_message = "the collector writes metrics and logs, nothing more"
  }

  assert {
    condition     = alltrue([for m in google_project_iam_member.collector : m.member == "principal://iam.googleapis.com/projects/123456789012/locations/global/workloadIdentityPools/test-project.svc.id.goog/subject/ns/qod-telemetry/sa/qod-otel-opentelemetry-collector"])
    error_message = "direct principal IAM on the collector's Kubernetes service account"
  }

  assert {
    condition     = module.qod.service_account.name == "qod-quack-on-demand" && alltrue([for m in google_project_iam_member.collector : !strcontains(m.member, "/sa/${module.qod.service_account.name}")])
    error_message = "QoD's service account, which query pods share, never gets a Google identity"
  }
}

run "in_cluster_telemetry_binds_nothing" {
  command = plan

  variables {
    telemetry_destination = "in_cluster"
  }

  assert {
    condition     = length(google_project_iam_member.collector) == 0
    error_message = "no Google role without the google_cloud destination"
  }
}

run "kube_api_holds_the_kubernetes_cluster_ip" {
  command = plan

  assert {
    condition     = length(local.kube_api.cidrs) == 2 && local.kube_api.cidrs[1] == "10.24.0.1/32" && local.kube_api.ports == [443]
    error_message = "the managers reach the kubernetes ClusterIP (first address of services_cidr) on 443"
  }
}

run "kube_api_holds_the_private_endpoint" {
  command = plan

  override_resource {
    target          = google_container_cluster.this
    override_during = plan
    values = {
      private_cluster_config = { private_endpoint = "10.10.0.2" }
    }
  }

  assert {
    condition     = local.kube_api.cidrs == ["10.10.0.2/32", "10.24.0.1/32"]
    error_message = "the managers reach the control plane's private endpoint (what the kubernetes endpoints hold) and the ClusterIP"
  }
}

run "nothing_is_exposed_by_default" {
  command = plan

  assert {
    condition     = output.lb_address == null
    error_message = "no load balancer while flightsql_allowed_cidrs is empty"
  }
}

run "outputs_for_operators" {
  command = plan

  variables {
    bucket_name = "qod-test-bucket"
  }

  assert {
    condition     = yamldecode(output.query_pool_placement).nodeSelector["qod.starlake.ai/pool"] == "query" && yamldecode(output.query_pool_placement).tolerations[0].effect == "NoSchedule"
    error_message = "the placement block to paste under a pool's cohorts"
  }

  assert {
    condition     = output.kubeconfig_command == "KUBECONFIG=$PWD/kubeconfig gcloud container clusters get-credentials qod-gke --zone europe-west1-b --project test-project"
    error_message = "credentials go to a kubeconfig of their own, never ~/.kube/config"
  }

  assert {
    condition     = output.empty_bucket_command == "gcloud storage rm -r 'gs://qod-test-bucket/**'" && output.data_path == "s3://qod-test-bucket/qod/"
    error_message = "the bucket is named in the outputs"
  }

  assert {
    condition     = strcontains(output.logs_command, "resource.labels.namespace_name=\"qod\"") && strcontains(output.logs_command, "logName=\"projects/test-project/logs/qod\" AND resource.type=\"k8s_container\"") && output.metrics_query == "process_uptime_seconds{job=\"quack-on-demand\", cluster=\"qod-gke\"}"
    error_message = "where to find QoD's logs and metrics with google_cloud"
  }

  assert {
    condition     = output.anywhere_cache_zone == null && output.collector_principal != null
    error_message = "no cache on the standard tier; the collector principal is shown"
  }
}
