terraform {
  required_providers {
    google = {
      source = "hashicorp/google"
    }
  }
}

locals {
  scheme = var.public ? "EXTERNAL" : "INTERNAL"
  ports  = concat(["31338", "9494"], var.rest_ui_public ? ["20900"] : [])
}

# The client address: a regional external IP (public mode) or a fixed
# internal IP in the subnet, below the VMs' .10+ range (private mode).
resource "google_compute_address" "lb" {
  name         = "${var.name}-fleet-lb"
  region       = var.region
  address_type = local.scheme
  subnetwork   = var.public ? null : var.subnet_id
  address      = var.public ? null : var.internal_ip
}

# A manager is healthy when its REST port answers /health. Every replica
# answers, leader or not, and serves FlightSQL.
resource "google_compute_region_health_check" "managers" {
  name                = "${var.name}-fleet-managers"
  region              = var.region
  check_interval_sec  = 5
  timeout_sec         = 5
  healthy_threshold   = 2
  unhealthy_threshold = 2

  http_health_check {
    port         = 20900
    request_path = "/health"
  }
}

# Only the manager VMs sit behind the load balancer (unmanaged group, one
# zone: every fleet VM shares it).
resource "google_compute_instance_group" "managers" {
  name      = "${var.name}-fleet-managers"
  zone      = var.zone
  network   = var.network_id
  instances = var.manager_self_links
}

# Passthrough (L4) backend: the client connection reaches a manager as is,
# with its source address, so the VM firewall does the filtering.
resource "google_compute_region_backend_service" "managers" {
  name                            = "${var.name}-fleet-managers"
  region                          = var.region
  protocol                        = "TCP"
  load_balancing_scheme           = local.scheme
  health_checks                   = [google_compute_region_health_check.managers.id]
  connection_draining_timeout_sec = 30

  backend {
    group          = google_compute_instance_group.managers.id
    balancing_mode = "CONNECTION"
  }
}

resource "google_compute_forwarding_rule" "clients" {
  name                  = "${var.name}-fleet-clients"
  region                = var.region
  load_balancing_scheme = local.scheme
  ip_protocol           = "TCP"
  ip_address            = google_compute_address.lb.address
  ports                 = local.ports
  backend_service       = google_compute_region_backend_service.managers.id
  network               = var.public ? null : var.network_id
  subnetwork            = var.public ? null : var.subnet_id
}
