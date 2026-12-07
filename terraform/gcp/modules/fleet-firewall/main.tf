terraform {
  required_providers {
    google = {
      source = "hashicorp/google"
    }
  }
}

# Fleet-only ingress rules, on top of the network module's SSH rule (which the
# fleet points at the IAP range). The passthrough load balancer keeps the
# client address, so filtering happens here, on the VMs. Client, REST/UI and
# health-check rules target the manager VMs only: the load balancer sends
# nothing to a worker-only VM.

# Clients through the load balancer: FlightSQL and the DuckDB `quack:` front
# door. No rule while the list is empty, so a fresh apply exposes nothing.
resource "google_compute_firewall" "clients" {
  count         = length(var.flightsql_allowed_cidrs) > 0 ? 1 : 0
  name          = "${var.name}-fleet-clients"
  network       = var.network_id
  direction     = "INGRESS"
  source_ranges = var.flightsql_allowed_cidrs
  target_tags   = [var.manager_tag]

  allow {
    protocol = "tcp"
    ports    = ["31338", "9494"]
  }
}

# REST/UI through the load balancer, only when rest_ui_public.
resource "google_compute_firewall" "rest_ui" {
  count         = var.rest_ui_public ? 1 : 0
  name          = "${var.name}-fleet-rest-ui"
  network       = var.network_id
  direction     = "INGRESS"
  source_ranges = [var.operator_cidr]
  target_tags   = [var.manager_tag]

  allow {
    protocol = "tcp"
    ports    = ["20900"]
  }
}

# Google's health checkers: 35.191.0.0/16 and 130.211.0.0/22 for every load
# balancer, plus 209.85.152.0/22 and 209.85.204.0/22 for external passthrough
# Network Load Balancers.
resource "google_compute_firewall" "health_checks" {
  name          = "${var.name}-fleet-health-checks"
  network       = var.network_id
  direction     = "INGRESS"
  source_ranges = ["35.191.0.0/16", "130.211.0.0/22", "209.85.152.0/22", "209.85.204.0/22"]
  target_tags   = [var.manager_tag]

  allow {
    protocol = "tcp"
    ports    = ["20900", "31338", "9494"]
  }
}

# Inside the fleet: worker heartbeats and REST (20900), the managers' internal
# listener the nodes call for verdicts (20901), the node port the managers
# dial (21900), the nodes' exchange port where they stream a distributed
# query's rows to each other (21901), and the client ports between VMs.
resource "google_compute_firewall" "internal" {
  name          = "${var.name}-fleet-internal"
  network       = var.network_id
  direction     = "INGRESS"
  source_ranges = [var.subnet_cidr]
  target_tags   = [var.target_tag]

  allow {
    protocol = "tcp"
    ports    = ["20900", "20901", "21900", "21901", "9494", "31338"]
  }
}
