locals {
  name       = var.name_prefix
  zone       = var.zone != "" ? var.zone : "${var.region}-b"
  public     = var.network_mode == "public"
  target_tag = "qod-fleet"
  # Manager VMs only: the load balancer targets, so the only VMs that take
  # client and health-check traffic.
  manager_tag = "qod-fleet-manager"
  # IAP TCP forwarding: the only SSH source (no VM has an external IP).
  iap_cidr = "35.235.240.0/20"

  # Fixed internal addresses: VM i is host 10+i of the subnet, managers first;
  # the internal load balancer (private mode) is host 5.
  vm_ips      = [for i in range(var.worker_count) : cidrhost(var.subnet_cidr, 10 + i)]
  manager_ips = slice(local.vm_ips, 0, min(var.manager_count, var.worker_count))
  lb_internal = cidrhost(var.subnet_cidr, 5)
}

# Hard-fails the plan when tls_mode = "provided" but the certificate material
# is missing (a `check` block would only warn).
resource "terraform_data" "tls_material_guard" {
  input = var.tls_mode

  lifecycle {
    precondition {
      condition     = var.tls_mode != "provided" || (length(var.tls_cert_pem) > 0 && length(var.tls_key_pem) > 0)
      error_message = "tls_mode = \"provided\" requires tls_cert_pem and tls_key_pem."
    }
  }
}

# Managers run on worker VMs, so there cannot be more managers than VMs.
resource "terraform_data" "topology_guard" {
  input = [var.worker_count, var.manager_count]

  lifecycle {
    precondition {
      condition     = var.manager_count <= var.worker_count
      error_message = "manager_count must not exceed worker_count: managers run on worker VMs."
    }
  }
}

# Left enabled on destroy: other workloads in the project may use them.
resource "google_project_service" "apis" {
  for_each = toset([
    "compute.googleapis.com",
    "sqladmin.googleapis.com",
    "servicenetworking.googleapis.com",
    "storage.googleapis.com",
    "iam.googleapis.com",
  ])
  service            = each.value
  disable_on_destroy = false
}

# VPC, subnet, Cloud NAT (always: no VM has an external IP) and the Private
# Service Access peering Cloud SQL needs. The module's SSH rule is pointed at
# the IAP range; the fleet's other ingress rules live in fleet-firewall.
module "network" {
  source                  = "../modules/network"
  name                    = local.name
  region                  = var.region
  cidr                    = var.subnet_cidr
  target_tag              = local.target_tag
  operator_cidr           = local.iap_cidr
  flightsql_allowed_cidrs = []
  rest_ui_public          = false
  enable_nat              = true
  enable_psa              = true

  depends_on = [google_project_service.apis]
}

module "fleet_firewall" {
  source                  = "../modules/fleet-firewall"
  name                    = local.name
  network_id              = module.network.network_id
  subnet_cidr             = var.subnet_cidr
  target_tag              = local.target_tag
  manager_tag             = local.manager_tag
  operator_cidr           = var.operator_cidr
  flightsql_allowed_cidrs = var.flightsql_allowed_cidrs
  rest_ui_public          = var.rest_ui_public
}

module "postgres" {
  source              = "../modules/postgres"
  name                = local.name
  region              = var.region
  tier                = var.db_tier
  disk_size_gb        = var.db_disk_size_gb
  deletion_protection = var.db_deletion_protection
  max_connections     = var.db_max_connections
  private_network     = module.network.sql_private_network

  depends_on = [google_project_service.apis]
}

module "storage" {
  source      = "../modules/storage"
  name        = local.name
  region      = var.region
  bucket_name = var.bucket_name

  depends_on = [google_project_service.apis]
}

# self-signed (default): ONE certificate for the whole fleet, generated here
# and installed on every manager like a provided one. The load balancer sends
# a client to any manager, so a client that pins the certificate (DuckDB's
# ssl_fingerprint) must get the same one from each. Same shape as QoD's own
# self-signed certificate: RSA, PKCS#8 key, localhost / 127.0.0.1, 10 years.
resource "tls_private_key" "fleet" {
  count     = var.tls_mode == "self-signed" ? 1 : 0
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_self_signed_cert" "fleet" {
  count           = var.tls_mode == "self-signed" ? 1 : 0
  private_key_pem = tls_private_key.fleet[0].private_key_pem

  subject {
    common_name = "localhost"
  }
  dns_names             = ["localhost"]
  ip_addresses          = ["127.0.0.1"]
  validity_period_hours = 87600
  allowed_uses          = ["digital_signature", "key_encipherment", "server_auth"]
}

locals {
  tls_cert_pem = var.tls_mode == "provided" ? var.tls_cert_pem : tls_self_signed_cert.fleet[0].cert_pem
  tls_key_pem  = var.tls_mode == "provided" ? var.tls_key_pem : tls_private_key.fleet[0].private_key_pem_pkcs8
}

resource "random_password" "jwt_secret" {
  length  = 48
  special = false
}

# Shared secret every worker heartbeat carries (QOD_FLEET_JOIN_TOKEN).
resource "random_password" "fleet_join_token" {
  length  = 48
  special = false
}

module "fleet_vm" {
  source          = "../modules/fleet-vm"
  name            = local.name
  zone            = local.zone
  machine_type    = var.machine_type
  image           = var.image
  local_ssd_count = var.local_ssd_count
  target_tag      = local.target_tag
  manager_tag     = local.manager_tag
  manager_count   = var.manager_count
  subnet_id       = module.network.subnet_id
  ips             = local.vm_ips
  ssh_public_key  = var.ssh_public_key

  # One script per VM. Only manager VMs get the PostgreSQL, storage and admin
  # secrets; a worker-only VM holds the join token and nothing else.
  user_data = [for i in range(var.worker_count) : templatefile("${path.module}/templates/cloud-init.sh.tftpl", {
    index                        = i
    is_manager                   = i < var.manager_count
    name_prefix                  = local.name
    vm_ip                        = local.vm_ips[i]
    manager_ips                  = local.manager_ips
    subnet_cidr                  = var.subnet_cidr
    qod_image                    = var.qod_image
    qod_version                  = var.qod_version
    haproxy_image                = var.haproxy_image
    fleet_join_token             = random_password.fleet_join_token.result
    pg_host                      = i < var.manager_count ? module.postgres.host : ""
    pg_port                      = module.postgres.port
    pg_user                      = i < var.manager_count ? module.postgres.username : ""
    pg_password                  = i < var.manager_count ? module.postgres.password : ""
    gcs_bucket                   = i < var.manager_count ? module.storage.bucket : ""
    hmac_access_id               = i < var.manager_count ? module.storage.access_id : ""
    hmac_secret                  = i < var.manager_count ? module.storage.secret : ""
    session_jwt_secret           = i < var.manager_count ? random_password.jwt_secret.result : ""
    admin_username               = var.admin_username
    admin_password               = i < var.manager_count ? var.admin_password : ""
    duckdb_memory_fraction       = var.duckdb_memory_fraction
    maintenance_enabled          = var.maintenance_enabled
    maintenance_min_interval_min = var.maintenance_min_interval_min
    tls_mode                     = var.tls_mode
    tls_cert_pem                 = i < var.manager_count ? local.tls_cert_pem : ""
    tls_key_pem                  = i < var.manager_count ? local.tls_key_pem : ""
  })]

  depends_on = [terraform_data.topology_guard, terraform_data.tls_material_guard]
}

module "fleet_lb" {
  source             = "../modules/fleet-lb"
  name               = local.name
  region             = var.region
  zone               = local.zone
  network_id         = module.network.network_id
  subnet_id          = module.network.subnet_id
  public             = local.public
  internal_ip        = local.lb_internal
  rest_ui_public     = var.rest_ui_public
  manager_self_links = slice(module.fleet_vm.self_links, 0, min(var.manager_count, var.worker_count))
}
