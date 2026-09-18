locals {
  name = var.name_prefix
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
  source       = "./modules/network"
  service_name = var.service_name
  region       = var.region
  name         = local.name
  cidr         = var.private_network_cidr
}

module "security" {
  source                  = "./modules/security"
  name                    = local.name
  flightsql_allowed_cidrs = var.flightsql_allowed_cidrs
  operator_cidr           = var.operator_cidr
  rest_ui_public          = var.rest_ui_public
}

module "postgres" {
  source               = "./modules/postgres"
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
  source       = "./modules/s3"
  service_name = var.service_name
  s3_region    = var.s3_region
  name         = local.name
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
  source               = "./modules/instance"
  name                 = local.name
  flavor               = var.instance_flavor
  image_name           = var.image_name
  ssh_public_key       = var.ssh_public_key
  secgroup_name        = module.security.secgroup_name
  network_openstack_id = module.network.network_openstack_id

  user_data = templatefile("${path.module}/templates/cloud-init.sh.tftpl", {
    qod_version                  = var.qod_version
    pg_host                      = module.postgres.host
    pg_port                      = module.postgres.port
    pg_user                      = module.postgres.username
    pg_password                  = module.postgres.password
    s3_bucket                    = module.s3.bucket
    s3_endpoint                  = module.s3.endpoint
    s3_region                    = module.s3.region
    s3_access_key_id             = module.s3.access_key_id
    s3_secret_access_key         = module.s3.secret_access_key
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
