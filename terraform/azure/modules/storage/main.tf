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
  prefix  = substr(replace(lower(var.name), "/[^a-z0-9]/", ""), 0, 8)
  premium = var.tier == "high_performance"
}

# A storage account dedicated to this deployment.
#
# - With shared keys on (the default, used by the VM stacks), QoD authenticates
#   with the account connection string, whose key is account-wide: acceptable
#   only because nothing else lives in this account.
# - With shared keys off (the Kubernetes stack), every caller signs with Entra
#   ID: QoD through Workload Identity, Terraform through
#   storage_use_azuread = true on its provider.
#
# tier = "high_performance" is a Premium block blob account: same Blob REST
# API and endpoint, lower latency, higher price per GB, no access tiers.
# Hierarchical namespace stays off on both tiers: QoD uses az:// (Blob API).
resource "azurerm_storage_account" "ducklake" {
  name                            = "${local.prefix}${random_string.suffix.result}"
  resource_group_name             = var.resource_group_name
  location                        = var.location
  account_kind                    = local.premium ? "BlockBlobStorage" : "StorageV2"
  account_tier                    = local.premium ? "Premium" : "Standard"
  account_replication_type        = var.replication_type
  is_hns_enabled                  = false
  min_tls_version                 = "TLS1_2"
  https_traffic_only_enabled      = true
  allow_nested_items_to_be_public = false
  shared_access_key_enabled       = var.shared_access_key_enabled
  default_to_oauth_authentication = !var.shared_access_key_enabled
}

# Created through the management plane (storage_account_id), not the blob
# data plane, so Terraform needs no data-plane access to the account.
resource "azurerm_storage_container" "ducklake" {
  name                  = "ducklake"
  storage_account_id    = azurerm_storage_account.ducklake.id
  container_access_type = "private"
}
