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

# Storage account names are global, 3 to 24 lowercase letters and digits.
resource "random_string" "suffix" {
  length  = 12
  upper   = false
  special = false
}

locals {
  prefix = substr(replace(lower(var.name), "/[^a-z0-9]/", ""), 0, 8)
}

# A storage account dedicated to this deployment. QoD (through DuckDB's
# azure extension) authenticates with the account connection string, whose
# key is account-wide: that is acceptable only because nothing else lives in
# this account.
resource "azurerm_storage_account" "ducklake" {
  name                            = "${local.prefix}${random_string.suffix.result}"
  resource_group_name             = var.resource_group_name
  location                        = var.location
  account_kind                    = "StorageV2"
  account_tier                    = "Standard"
  account_replication_type        = "LRS"
  min_tls_version                 = "TLS1_2"
  https_traffic_only_enabled      = true
  allow_nested_items_to_be_public = false
  shared_access_key_enabled       = true
}

# Created through the management plane (storage_account_id), not the blob
# data plane, so Terraform needs no data-plane access to the account.
resource "azurerm_storage_container" "ducklake" {
  name                  = "ducklake"
  storage_account_id    = azurerm_storage_account.ducklake.id
  container_access_type = "private"
}
