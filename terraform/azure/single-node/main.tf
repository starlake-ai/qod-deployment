locals {
  name       = var.name_prefix
  managed_pg = var.postgres_mode == "managed"
  use_s3     = var.ducklake_storage == "s3"
  public     = var.network_mode == "public"
  # Either local mode needs the persistent data disk.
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

# One resource group holds the whole deployment, so teardown is one place.
resource "azurerm_resource_group" "this" {
  name     = "${local.name}-rg"
  location = var.location
}

module "network" {
  source                  = "../modules/network"
  name                    = local.name
  location                = var.location
  resource_group_name     = azurerm_resource_group.this.name
  vnet_cidr               = var.vnet_cidr
  enable_postgres_subnet  = local.managed_pg
  enable_nat              = !local.public
  operator_cidr           = var.operator_cidr
  flightsql_allowed_cidrs = var.flightsql_allowed_cidrs
  rest_ui_public          = var.rest_ui_public
}

module "postgres" {
  count               = local.managed_pg ? 1 : 0
  source              = "../modules/postgres"
  name                = local.name
  location            = var.location
  resource_group_name = azurerm_resource_group.this.name
  vnet_id             = module.network.vnet_id
  subnet_id           = module.network.postgres_subnet_id
  pg_version          = var.db_version
  sku_name            = var.db_sku
  storage_mb          = var.db_storage_mb
}

module "storage" {
  count               = local.use_s3 ? 1 : 0
  source              = "../modules/storage"
  name                = local.name
  location            = var.location
  resource_group_name = azurerm_resource_group.this.name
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
  location            = var.location
  resource_group_name = azurerm_resource_group.this.name
  subnet_id           = module.network.vm_subnet_id
  vm_size             = var.vm_size
  ssh_public_key      = var.ssh_public_key
  public              = local.public
  attach_data_volume  = local.data_volume
  data_disk_size_gb   = var.data_volume_size_gb
  data_disk_type      = var.data_volume_type

  user_data = templatefile("${path.module}/templates/cloud-init.sh.tftpl", {
    qod_image                    = var.qod_image
    qod_version                  = var.qod_version
    postgres_mode                = var.postgres_mode
    ducklake_storage             = var.ducklake_storage
    local_postgres_image         = var.local_postgres_image
    data_volume                  = local.data_volume
    pg_host                      = local.managed_pg ? module.postgres[0].host : "127.0.0.1"
    pg_port                      = local.managed_pg ? module.postgres[0].port : 5432
    pg_user                      = local.managed_pg ? module.postgres[0].username : "qod"
    pg_password                  = local.managed_pg ? module.postgres[0].password : random_password.local_pg[0].result
    azure_connection_string      = local.use_s3 ? module.storage[0].connection_string : ""
    azure_container              = local.use_s3 ? module.storage[0].container : ""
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
