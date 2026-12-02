terraform {
  required_providers {
    google = {
      source = "hashicorp/google"
    }
  }
}

# Dedicated VPC; no auto subnets, so the only subnet is the one below.
resource "google_compute_network" "vpc" {
  name                    = "${var.name}-vpc"
  auto_create_subnetworks = false
}

# Private Google Access: GCS (and other Google APIs) stay reachable without
# an external IP, so private mode does not push bucket traffic through NAT.
resource "google_compute_subnetwork" "subnet" {
  name                     = "${var.name}-subnet"
  region                   = var.region
  network                  = google_compute_network.vpc.id
  ip_cidr_range            = var.cidr
  private_ip_google_access = true

  # GKE Pods and Services draw from named secondary ranges. Declared here, so
  # GKE never adds ranges out of band (Terraform would then show drift).
  dynamic "secondary_ip_range" {
    for_each = var.secondary_ranges
    content {
      range_name    = secondary_ip_range.key
      ip_cidr_range = secondary_ip_range.value
    }
  }
}

# --- Firewall (SR-4) ---------------------------------------------------------
# A custom VPC denies all ingress by default; these rules are the only way in,
# and only for instances tagged qod-manager. Egress stays open (package
# installs, image pulls, GCS). GKE stacks set vm_firewall = false: GKE writes
# its own node, control plane, load balancer and health-check rules.
resource "google_compute_firewall" "ssh" {
  count         = var.vm_firewall ? 1 : 0
  name          = "${var.name}-ssh"
  network       = google_compute_network.vpc.id
  direction     = "INGRESS"
  source_ranges = [var.operator_cidr]
  target_tags   = [var.target_tag]

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }

  lifecycle {
    precondition {
      condition     = var.target_tag != "" && var.operator_cidr != ""
      error_message = "vm_firewall = true needs target_tag and operator_cidr."
    }
  }
}

# The rule had no count before vm_firewall existed: keep the existing object.
moved {
  from = google_compute_firewall.ssh
  to   = google_compute_firewall.ssh[0]
}

# FlightSQL edge: no rule at all while the list is empty, so a fresh apply
# exposes nothing until the operator opts in.
resource "google_compute_firewall" "flightsql" {
  count         = var.vm_firewall && length(var.flightsql_allowed_cidrs) > 0 ? 1 : 0
  name          = "${var.name}-flightsql"
  network       = google_compute_network.vpc.id
  direction     = "INGRESS"
  source_ranges = var.flightsql_allowed_cidrs
  target_tags   = [var.target_tag]

  allow {
    protocol = "tcp"
    ports    = ["31338"]
  }
}

# REST/UI is closed by default (SR-3): the service binds 0.0.0.0 on the host
# network, so the firewall is what keeps the management plane private. Reach
# it via `ssh -L 20900:localhost:20900` unless rest_ui_public is set.
resource "google_compute_firewall" "rest_ui" {
  count         = var.vm_firewall && var.rest_ui_public ? 1 : 0
  name          = "${var.name}-rest-ui"
  network       = google_compute_network.vpc.id
  direction     = "INGRESS"
  source_ranges = [var.operator_cidr]
  target_tags   = [var.target_tag]

  allow {
    protocol = "tcp"
    ports    = ["20900"]
  }
}

# --- Egress for a VM with no external IP (network_mode = "private") ----------
resource "google_compute_router" "router" {
  count   = var.enable_nat ? 1 : 0
  name    = "${var.name}-router"
  region  = var.region
  network = google_compute_network.vpc.id
}

resource "google_compute_router_nat" "nat" {
  count                              = var.enable_nat ? 1 : 0
  name                               = "${var.name}-nat"
  router                             = google_compute_router.router[0].name
  region                             = var.region
  nat_ip_allocate_option             = "AUTO_ONLY"
  source_subnetwork_ip_ranges_to_nat = "LIST_OF_SUBNETWORKS"

  subnetwork {
    name                    = google_compute_subnetwork.subnet.id
    source_ip_ranges_to_nat = ["ALL_IP_RANGES"]
  }
}

# --- Private Service Access for Cloud SQL (postgres_mode = "managed") --------
# Cloud SQL private IP lives in a Google-managed VPC peered with this one:
# reserve a range for it and open the peering.
resource "google_compute_global_address" "psa" {
  count         = var.enable_psa ? 1 : 0
  name          = "${var.name}-psa"
  purpose       = "VPC_PEERING"
  address_type  = "INTERNAL"
  prefix_length = 16
  network       = google_compute_network.vpc.id

  # After the subnet: Google picks this /16 among the ranges the VPC does not
  # use yet, so the subnet's ranges (the secondary ones too) must exist first.
  depends_on = [google_compute_subnetwork.subnet]
}

resource "google_service_networking_connection" "psa" {
  count                   = var.enable_psa ? 1 : 0
  network                 = google_compute_network.vpc.id
  service                 = "servicenetworking.googleapis.com"
  reserved_peering_ranges = [google_compute_global_address.psa[0].name]
  # ABANDON on destroy: right after Cloud SQL is deleted, Google still counts
  # it as a producer and refuses to remove the peering for several minutes.
  # The peering goes away with the VPC.
  deletion_policy = "ABANDON"
}
