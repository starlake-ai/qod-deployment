# The nodes' identity: what GKE needs (logs, metrics, Artifact Registry pulls)
# and nothing else, not the project's default compute account, which holds
# Editor. With GKE_METADATA no pod ever sees it.
resource "google_service_account" "nodes" {
  account_id   = "${local.name}-nodes"
  display_name = "${local.name} GKE nodes (terraform-managed)"

  depends_on = [google_project_service.apis]
}

resource "google_project_iam_member" "nodes" {
  project = var.project
  role    = "roles/container.defaultNodeServiceAccount"
  member  = "serviceAccount:${google_service_account.nodes.email}"
}

# Zonal GKE Standard. No default node pool: the two pools below are the only
# ones (needs GKE 1.36.4-gke.1469000 or later, which the REGULAR channel serves).
resource "google_container_cluster" "this" {
  name                = local.name
  location            = local.zone
  deletion_protection = var.deletion_protection

  network         = module.network.network_id
  subnetwork      = module.network.subnet_id
  networking_mode = "VPC_NATIVE"

  ip_allocation_policy {
    cluster_secondary_range_name  = "pods"
    services_secondary_range_name = "services"
  }

  # Dataplane V2 (GKE's Cilium) enforces NetworkPolicy with no network_policy
  # block, and its ipBlock rules match the control plane's private endpoint.
  datapath_provider = "ADVANCED_DATAPATH"

  release_channel {
    channel = var.release_channel
  }

  workload_identity_config {
    workload_pool = "${var.project}.svc.id.goog"
  }

  # Private nodes: no external IP. Image pulls leave through Cloud NAT; GCS,
  # Cloud Logging and Cloud Monitoring through Private Google Access. The
  # public endpoint stays, for Terraform and kubectl, behind the authorized
  # networks below.
  private_cluster_config {
    enable_private_nodes    = true
    enable_private_endpoint = false
  }

  control_plane_endpoints_config {
    ip_endpoints_config {
      # Newer GKE versions turn direct IP access off unless told otherwise;
      # the kubernetes and helm providers and kubectl use it.
      enabled = true
    }
  }

  master_authorized_networks_config {
    gcp_public_cidrs_access_enabled = false

    dynamic "cidr_blocks" {
      for_each = local.api_cidrs
      content {
        cidr_block   = cidr_blocks.value
        display_name = "terraform-managed"
      }
    }
  }

  # GKE's own agent would ship the QoD containers' logs to Cloud Logging too,
  # doubling the collector's (and their cost): system components only.
  logging_config {
    enable_components = ["SYSTEM_COMPONENTS"]
  }

  depends_on = [google_project_service.apis]

  lifecycle {
    postcondition {
      condition     = try(length(self.private_cluster_config[0].private_endpoint) > 0, false)
      error_message = "GKE returned no private endpoint, so the managers' Kubernetes API egress (kube_api) has no address to allow. See \"Kubernetes API egress\" in the README."
    }
  }
}

resource "google_container_node_pool" "system" {
  name       = "system"
  cluster    = google_container_cluster.this.name
  location   = local.zone
  node_count = var.system_node_count

  node_config {
    machine_type    = var.system_machine_type
    disk_type       = "pd-balanced"
    disk_size_gb    = 50
    service_account = google_service_account.nodes.email
    oauth_scopes    = ["https://www.googleapis.com/auth/cloud-platform"]
    labels          = { "qod.starlake.ai/pool" = "system" }

    # Pods get only the identity bound to their Kubernetes service account
    # (Workload Identity), never the node's.
    workload_metadata_config {
      mode = "GKE_METADATA"
    }

    shielded_instance_config {
      enable_secure_boot          = true
      enable_integrity_monitoring = true
    }
  }

  management {
    auto_repair  = true
    auto_upgrade = true
  }

  depends_on = [google_project_iam_member.nodes]
}

resource "google_container_node_pool" "query" {
  name     = "query"
  cluster  = google_container_cluster.this.name
  location = local.zone
  # The cluster's zone, written out: with high_performance it is the Anywhere
  # Cache zone, so the query pods read through the cache.
  node_locations = [local.zone]
  node_count     = var.query_node_count

  node_config {
    machine_type    = var.query_machine_type
    disk_type       = local.query_boot_disk_type
    disk_size_gb    = 50
    service_account = google_service_account.nodes.email
    oauth_scopes    = ["https://www.googleapis.com/auth/cloud-platform"]
    labels          = local.query_placement.nodeSelector

    # kubelet, container layers and emptyDir volumes (QoD's /duckdb-tmp spill)
    # on the local SSDs, which GKE stripes into one volume.
    ephemeral_storage_local_ssd_config {
      local_ssd_count = var.query_local_ssd_count
    }

    taint {
      key    = local.query_taint.key
      value  = local.query_taint.value
      effect = "NO_SCHEDULE"
    }

    workload_metadata_config {
      mode = "GKE_METADATA"
    }

    shielded_instance_config {
      enable_secure_boot          = true
      enable_integrity_monitoring = true
    }
  }

  management {
    auto_repair  = true
    auto_upgrade = true
  }

  depends_on = [google_project_iam_member.nodes]
}
