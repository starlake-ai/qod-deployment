locals {
  name             = var.name_prefix
  zone             = var.zone != "" ? var.zone : "${var.region}-b"
  high_performance = var.object_storage_tier == "high_performance"
  google_cloud     = var.telemetry_destination == "google_cloud"

  # Who reaches the Kubernetes API's public endpoint.
  api_cidrs = distinct(concat([var.operator_cidr], var.api_authorized_cidrs))

  # The Gen 4 machine series (C4, C4A, C4D, C4N, N4, H4D) boot only from Hyperdisk.
  query_boot_disk_type = var.query_boot_disk_type != "" ? var.query_boot_disk_type : (
    can(regex("^(c4|n4|h4)[a-z]*-", var.query_machine_type)) ? "hyperdisk-balanced" : "pd-balanced"
  )

  # QoD keeps a pool's query pods on the query nodes through the pool's cohort
  # placement (query_pool_placement); the taint keeps everything else off.
  query_taint = { key = "qod.starlake.ai/query", value = "true" }
  query_placement = {
    nodeSelector = { "qod.starlake.ai/pool" = "query" }
    tolerations  = [{ key = local.query_taint.key, operator = "Equal", value = local.query_taint.value, effect = "NoSchedule" }]
  }
}

# Left enabled on destroy: other workloads in the project may use them.
resource "google_project_service" "apis" {
  for_each = toset([
    "compute.googleapis.com",
    "container.googleapis.com",
    "sqladmin.googleapis.com",
    "servicenetworking.googleapis.com",
    "storage.googleapis.com",
    "iam.googleapis.com",
    "monitoring.googleapis.com",
    "logging.googleapis.com",
  ])
  service            = each.value
  disable_on_destroy = false

  depends_on = [terraform_data.inputs]
}

# A VPC of its own (the project may have no default one): the node subnet with
# Private Google Access and the Pods and Services ranges, Cloud NAT for the
# private nodes' image pulls (ghcr.io, Docker Hub), and Private Service Access
# for Cloud SQL. No VM firewall rule: GKE writes its own.
module "network" {
  source = "../modules/network"

  name   = local.name
  region = var.region
  cidr   = var.subnet_cidr
  secondary_ranges = {
    pods     = var.pods_cidr
    services = var.services_cidr
  }
  vm_firewall = false
  enable_nat  = true
  enable_psa  = true

  depends_on = [google_project_service.apis]
}
