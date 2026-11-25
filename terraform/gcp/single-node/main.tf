locals {
  name       = var.name_prefix
  zone       = var.zone != "" ? var.zone : "${var.region}-b"
  managed_pg = var.postgres_mode == "managed"
  use_s3     = var.ducklake_storage == "s3"
  public     = var.network_mode == "public"
  # Either local mode needs the persistent data disk.
  data_volume = !local.managed_pg || !local.use_s3
  target_tag  = "qod-manager"

  # Only the APIs the chosen modes use.
  services = toset(concat(
    ["compute.googleapis.com"],
    local.managed_pg ? ["sqladmin.googleapis.com", "servicenetworking.googleapis.com"] : [],
    local.use_s3 ? ["storage.googleapis.com", "iam.googleapis.com"] : [],
  ))
}

# Hard-fails the plan (not just a warning) when tls_mode = "provided" but the
# certificate material is missing. A `check` block only ever reports a
# warning, so it cannot actually stop `terraform apply`; terraform_data needs
# no provider and exists solely to carry this lifecycle precondition.
resource "terraform_data" "tls_material_guard" {
  input = var.tls_mode

  lifecycle {
    precondition {
      condition     = var.tls_mode != "provided" || (length(var.tls_cert_pem) > 0 && length(var.tls_key_pem) > 0)
      error_message = "tls_mode = \"provided\" requires tls_cert_pem and tls_key_pem."
    }
  }
}

# Left enabled on destroy: other workloads in the project may use them.
resource "google_project_service" "apis" {
  for_each           = local.services
  service            = each.value
  disable_on_destroy = false
}

module "network" {
  source                  = "../modules/network"
  name                    = local.name
  region                  = var.region
  cidr                    = var.subnet_cidr
  target_tag              = local.target_tag
  operator_cidr           = var.operator_cidr
  flightsql_allowed_cidrs = var.flightsql_allowed_cidrs
  rest_ui_public          = var.rest_ui_public
  enable_nat              = !local.public
  enable_psa              = local.managed_pg

  depends_on = [google_project_service.apis]
}

module "postgres" {
  count               = local.managed_pg ? 1 : 0
  source              = "../modules/postgres"
  name                = local.name
  region              = var.region
  tier                = var.db_tier
  disk_size_gb        = var.db_disk_size_gb
  deletion_protection = var.db_deletion_protection
  private_network     = module.network.sql_private_network

  depends_on = [google_project_service.apis]
}

module "storage" {
  count  = local.use_s3 ? 1 : 0
  source = "../modules/storage"
  name   = local.name
  region = var.region

  depends_on = [google_project_service.apis]
}

module "disk" {
  count   = local.data_volume ? 1 : 0
  source  = "../modules/disk"
  name    = local.name
  zone    = local.zone
  size_gb = var.data_volume_size_gb
  type    = var.data_volume_type

  depends_on = [google_project_service.apis]
}

# Password of the local PostgreSQL superuser (postgres_mode = "local"). It
# only ever listens on 127.0.0.1, but it still gets a real secret (SR-1).
resource "random_password" "local_pg" {
  count   = local.managed_pg ? 0 : 1
  length  = 32
  special = false
}

resource "random_password" "api_key" {
  length  = 40
  special = false
}

resource "random_password" "jwt_secret" {
  length  = 48
  special = false
}

module "instance" {
  source              = "../modules/instance"
  name                = local.name
  region              = var.region
  zone                = local.zone
  machine_type        = var.machine_type
  image               = var.image
  local_ssd_count     = var.local_ssd_count
  target_tag          = local.target_tag
  subnet_id           = module.network.subnet_id
  public              = local.public
  attach_data_volume  = local.data_volume
  data_disk_self_link = local.data_volume ? module.disk[0].self_link : ""
  ssh_public_key      = var.ssh_public_key

  user_data = templatefile("${path.module}/templates/cloud-init.sh.tftpl", {
    qod_image                    = var.qod_image
    qod_version                  = var.qod_version
    postgres_mode                = var.postgres_mode
    ducklake_storage             = var.ducklake_storage
    local_postgres_image         = var.local_postgres_image
    data_disk                    = local.data_volume
    pg_host                      = local.managed_pg ? module.postgres[0].host : "127.0.0.1"
    pg_port                      = local.managed_pg ? module.postgres[0].port : 5432
    pg_user                      = local.managed_pg ? module.postgres[0].username : "qod"
    pg_password                  = local.managed_pg ? module.postgres[0].password : random_password.local_pg[0].result
    gcs_bucket                   = local.use_s3 ? module.storage[0].bucket : ""
    hmac_access_id               = local.use_s3 ? module.storage[0].access_id : ""
    hmac_secret                  = local.use_s3 ? module.storage[0].secret : ""
    api_key                      = random_password.api_key.result
    session_jwt_secret           = random_password.jwt_secret.result
    admin_username               = var.admin_username
    admin_password               = var.admin_password
    duckdb_memory_fraction       = var.duckdb_memory_fraction
    maintenance_enabled          = var.maintenance_enabled
    maintenance_min_interval_min = var.maintenance_min_interval_min
    tls_mode                     = var.tls_mode
    tls_cert_pem                 = var.tls_cert_pem
    tls_key_pem                  = var.tls_key_pem
  })
}
