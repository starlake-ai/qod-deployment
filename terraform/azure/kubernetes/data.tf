# Catalog: Flexible Server with private access (delegated subnet, private DNS
# zone linked to the VNet). QoD connects as the administrator, who has
# CREATEDB without SUPERUSER. TLS stays required (require_secure_transport):
# QoD's JDBC and libpq clients negotiate it by default (sslmode prefer).
module "postgres" {
  source              = "../modules/postgres"
  name                = local.name
  location            = var.location
  resource_group_name = azurerm_resource_group.this.name
  vnet_id             = azurerm_virtual_network.this.id
  subnet_id           = azurerm_subnet.postgres.id
  pg_version          = var.db_version
  sku_name            = var.db_sku
  storage_mb          = var.db_storage_mb
}

# Data: a dedicated account with shared keys off. QoD signs with Entra ID
# through Workload Identity.
module "storage" {
  source                    = "../modules/storage"
  name                      = local.name
  location                  = var.location
  resource_group_name       = azurerm_resource_group.this.name
  tier                      = var.object_storage_tier
  replication_type          = var.storage_replication_type
  shared_access_key_enabled = false
}

locals {
  # az://<container>/<prefix>/: the Blob API, which works on both tiers. The
  # account name reaches DuckDB through azure.account_name.
  data_path = "az://${module.storage.container}/qod/"
}

# QoD's identity. The query pods run under the module's service account,
# whose token the federated credential in workload-identity.tf accepts. The
# role is scoped to the container, not the account.
resource "azurerm_user_assigned_identity" "qod" {
  name                = "${local.name}-qod"
  location            = var.location
  resource_group_name = azurerm_resource_group.this.name
}

resource "azurerm_role_assignment" "qod_blob" {
  scope                = module.storage.container_id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_user_assigned_identity.qod.principal_id
  principal_type       = "ServicePrincipal"
}
