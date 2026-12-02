# terraform/azure/modules/storage, tested from this stack (which pins its
# providers). The single-node and fleet tests cover the defaults through
# their own stacks.
mock_provider "azurerm" {
  mock_resource "azurerm_storage_account" {
    defaults = {
      id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/qodaks-rg/providers/Microsoft.Storage/storageAccounts/qodaks000000000000"
    }
  }
}
mock_provider "random" {}

variables {
  name                = "qodaks"
  location            = "westeurope"
  resource_group_name = "qodaks-rg"
}

run "defaults_are_unchanged" {
  command = plan

  module {
    source = "../modules/storage"
  }

  assert {
    condition = (
      azurerm_storage_account.ducklake.account_kind == "StorageV2" &&
      azurerm_storage_account.ducklake.account_tier == "Standard" &&
      azurerm_storage_account.ducklake.account_replication_type == "LRS" &&
      azurerm_storage_account.ducklake.shared_access_key_enabled == true &&
      azurerm_storage_account.ducklake.default_to_oauth_authentication == false
    )
    error_message = "defaults: the StorageV2 Standard LRS account with keys the VM stacks use"
  }
}

run "high_performance_is_premium_block_blob" {
  command = plan

  module {
    source = "../modules/storage"
  }

  variables {
    tier             = "high_performance"
    replication_type = "ZRS"
  }

  assert {
    condition = (
      azurerm_storage_account.ducklake.account_kind == "BlockBlobStorage" &&
      azurerm_storage_account.ducklake.account_tier == "Premium" &&
      azurerm_storage_account.ducklake.account_replication_type == "ZRS" &&
      azurerm_storage_account.ducklake.is_hns_enabled == false
    )
    error_message = "high_performance: Premium block blob, hierarchical namespace off"
  }
}

run "shared_keys_off" {
  command = apply

  module {
    source = "../modules/storage"
  }

  variables {
    shared_access_key_enabled = false
  }

  assert {
    condition     = azurerm_storage_account.ducklake.shared_access_key_enabled == false && azurerm_storage_account.ducklake.default_to_oauth_authentication == true
    error_message = "keys off: Entra ID only, and the portal defaults to it"
  }

  assert {
    condition     = output.connection_string == null
    error_message = "no connection string without keys"
  }

  assert {
    condition     = output.account_id == azurerm_storage_account.ducklake.id && output.container_id == azurerm_storage_container.ducklake.id
    error_message = "account and container ids are outputs (role assignment scopes)"
  }
}

run "rejects_bad_choices" {
  command = plan

  module {
    source = "../modules/storage"
  }

  variables {
    tier             = "premium"
    replication_type = "GRS"
  }

  expect_failures = [var.tier, var.replication_type]
}
