mock_provider "azurerm" {}

mock_provider "random" {}

variables {
  operator_cidr  = "203.0.113.4/32"
  ssh_public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIN2o39s30GQkkZsk9UJ7GEkwp8lLQoG9g1LbF0dEcXAN qod-test"
  admin_password = "a-long-enough-password"
}

run "defaults_close_flightsql" {
  command = plan

  assert {
    condition     = contains(module.network.nsg_rule_names, "deny-vnet-inbound") && !contains(module.network.nsg_rule_names, "vm-subnet-internal")
    error_message = "the single node takes nothing from the rest of the VNet"
  }

  # SR-4: with the default empty CIDR list, no FlightSQL ingress rule exists.
  assert {
    condition     = length(var.flightsql_allowed_cidrs) == 0
    error_message = "default flightsql_allowed_cidrs must be empty"
  }
}

run "default_setup_is_managed_blob_public" {
  command = plan

  assert {
    condition     = length(module.postgres) == 1 && length(module.storage) == 1
    error_message = "defaults must provision Flexible Server and a storage account"
  }

  assert {
    condition     = output.data_disk_id == null
    error_message = "no data disk without a local mode"
  }

  assert {
    condition     = length(module.network.nat_gateway_ids) == 0
    error_message = "public mode must not create a NAT gateway"
  }

  assert {
    condition     = output.pg_port == 5432
    error_message = "Flexible Server listens on 5432"
  }
}

run "local_setup_drops_managed_services" {
  command = plan

  variables {
    postgres_mode    = "local"
    ducklake_storage = "local"
  }

  assert {
    condition     = length(module.postgres) == 0 && length(module.storage) == 0
    error_message = "local modes must not provision Flexible Server or a storage account"
  }

  assert {
    condition     = length(random_password.local_pg) == 1
    error_message = "local PostgreSQL needs a generated password"
  }

  assert {
    condition     = output.pg_host == "127.0.0.1" && output.storage_account == null && output.ducklake_container == null
    error_message = "local modes point QoD at 127.0.0.1 and expose no storage account"
  }
}

run "local_postgres_alone_keeps_blob_storage" {
  command = plan

  variables {
    postgres_mode = "local"
  }

  assert {
    condition     = length(module.postgres) == 0 && length(module.storage) == 1
    error_message = "postgres_mode = local with Blob storage: storage account kept, no Flexible Server"
  }
}

run "private_network_adds_nat_and_drops_public_ip" {
  command = plan

  variables {
    network_mode = "private"
  }

  assert {
    condition     = length(module.network.nat_gateway_ids) == 1
    error_message = "private mode needs a NAT gateway for egress"
  }

  assert {
    condition     = output.manager_public_ip == null
    error_message = "private mode must not allocate a public IP"
  }
}

run "rejects_unknown_setup_values" {
  command = plan

  variables {
    ducklake_storage = "nvme"
    postgres_mode    = "rds"
    network_mode     = "vpn"
  }

  expect_failures = [var.ducklake_storage, var.postgres_mode, var.network_mode]
}

run "rejects_unpinned_version" {
  command = plan

  variables {
    qod_version = "latest"
  }

  expect_failures = [var.qod_version]
}

run "rejects_unpinned_postgres_image" {
  command = plan

  variables {
    local_postgres_image = "postgres:latest"
  }

  expect_failures = [var.local_postgres_image]
}

run "rejects_default_admin_password" {
  command = plan

  variables {
    admin_password = "admin"
  }

  expect_failures = [var.admin_password]
}

run "rejects_provided_tls_without_material" {
  command = plan

  variables {
    tls_mode = "provided"
  }

  expect_failures = [terraform_data.tls_material_guard]
}
