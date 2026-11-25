locals {
  name       = var.name_prefix
  managed_pg = var.postgres_mode == "managed"
  use_s3     = var.ducklake_storage == "s3"
  public     = var.network_mode == "public"
  # Either local mode needs the persistent data volume.
  data_volume = !local.managed_pg || !local.use_s3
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

module "network" {
  source         = "../modules/network"
  service_name   = var.service_name
  region         = var.region
  name           = local.name
  cidr           = var.private_network_cidr
  enable_gateway = !local.public
  gateway_model  = var.gateway_model
}

module "security" {
  source                  = "../modules/security"
  name                    = local.name
  flightsql_allowed_cidrs = var.flightsql_allowed_cidrs
  operator_cidr           = var.operator_cidr
  rest_ui_public          = var.rest_ui_public
}

module "postgres" {
  count                = local.managed_pg ? 1 : 0
  source               = "../modules/postgres"
  service_name         = var.service_name
  region               = var.region
  name                 = local.name
  plan                 = var.db_plan
  flavor               = var.db_flavor
  pg_version           = var.db_version
  deletion_protection  = var.db_deletion_protection
  port_override        = var.db_port_override
  network_openstack_id = module.network.network_openstack_id
  subnet_id            = module.network.subnet_id
}

module "s3" {
  count        = local.use_s3 ? 1 : 0
  source       = "../modules/s3"
  service_name = var.service_name
  s3_region    = var.s3_region
  name         = local.name
}

module "volume" {
  count       = local.data_volume ? 1 : 0
  source      = "../modules/volume"
  name        = local.name
  size_gb     = var.data_volume_size_gb
  volume_type = var.data_volume_type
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
  source               = "../modules/instance"
  name                 = local.name
  flavor               = var.instance_flavor
  image_name           = var.image_name
  ssh_public_key       = var.ssh_public_key
  secgroup_name        = module.security.secgroup_name
  network_openstack_id = module.network.network_openstack_id
  public               = local.public
  attach_data_volume   = local.data_volume
  data_volume_id       = local.data_volume ? module.volume[0].id : ""

  user_data = templatefile("${path.module}/templates/cloud-init.sh.tftpl", {
    qod_image                    = var.qod_image
    qod_version                  = var.qod_version
    postgres_mode                = var.postgres_mode
    ducklake_storage             = var.ducklake_storage
    local_postgres_image         = var.local_postgres_image
    data_volume_id               = local.data_volume ? module.volume[0].id : ""
    pg_host                      = local.managed_pg ? module.postgres[0].host : "127.0.0.1"
    pg_port                      = local.managed_pg ? module.postgres[0].port : 5432
    pg_user                      = local.managed_pg ? module.postgres[0].username : "qod"
    pg_password                  = local.managed_pg ? module.postgres[0].password : random_password.local_pg[0].result
    s3_bucket                    = local.use_s3 ? module.s3[0].bucket : ""
    s3_endpoint                  = local.use_s3 ? module.s3[0].endpoint : ""
    s3_region                    = local.use_s3 ? module.s3[0].region : ""
    s3_access_key_id             = local.use_s3 ? module.s3[0].access_key_id : ""
    s3_secret_access_key         = local.use_s3 ? module.s3[0].secret_access_key : ""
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
