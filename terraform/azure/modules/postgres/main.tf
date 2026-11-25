terraform {
  required_providers {
    azurerm = {
      source = "hashicorp/azurerm"
    }
    random = {
      source = "hashicorp/random"
    }
  }
}

# Server names are global (they become <name>.postgres.database.azure.com):
# a random suffix keeps two deployments from colliding.
resource "random_string" "suffix" {
  length  = 6
  upper   = false
  special = false
}

resource "random_password" "admin" {
  length  = 32
  special = false
}

# Private access: the server lives in the delegated subnet, has no public
# endpoint, and resolves through this private DNS zone linked to the VNet.
resource "azurerm_private_dns_zone" "pg" {
  name                = "${var.name}.private.postgres.database.azure.com"
  resource_group_name = var.resource_group_name
}

resource "azurerm_private_dns_zone_virtual_network_link" "pg" {
  name                  = "${var.name}-pg-link"
  resource_group_name   = var.resource_group_name
  private_dns_zone_name = azurerm_private_dns_zone.pg.name
  virtual_network_id    = var.vnet_id
  registration_enabled  = false
}

# QoD connects as the administrator. It must hold CREATEDB (QoD creates one
# database per tenant-db at runtime): the Flexible Server administrator is a
# member of azure_pg_admin and has CREATEDB and CREATEROLE, though not
# SUPERUSER. The `postgres` maintenance database QoD creates tenant
# databases from exists on every Flexible Server, so no extra step is needed.
resource "azurerm_postgresql_flexible_server" "pg" {
  name                          = "${var.name}-pg-${random_string.suffix.result}"
  resource_group_name           = var.resource_group_name
  location                      = var.location
  version                       = var.pg_version
  sku_name                      = var.sku_name
  storage_mb                    = var.storage_mb
  delegated_subnet_id           = var.subnet_id
  private_dns_zone_id           = azurerm_private_dns_zone.pg.id
  public_network_access_enabled = false
  administrator_login           = "qodadmin"
  administrator_password        = random_password.admin.result

  # Azure picks an availability zone when none is given and reports it back;
  # ignoring it keeps later plans from trying to move the server.
  lifecycle {
    ignore_changes = [zone]
  }

  depends_on = [azurerm_private_dns_zone_virtual_network_link.pg]
}

# The control-plane database QoD expects (QOD_PG_DBNAME=qod). Tenant
# databases are created by QoD itself at runtime.
resource "azurerm_postgresql_flexible_server_database" "qod" {
  name      = "qod"
  server_id = azurerm_postgresql_flexible_server.pg.id
  charset   = "UTF8"
  collation = "en_US.utf8"
}
