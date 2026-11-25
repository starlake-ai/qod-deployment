mock_provider "google" {}

mock_provider "random" {}

variables {
  project        = "qod-test-project"
  region         = "europe-west1"
  operator_cidr  = "203.0.113.4/32"
  ssh_public_key = "ssh-ed25519 AAAA test"
  admin_password = "a-long-enough-password"
}

run "defaults_close_flightsql" {
  command = plan

  # SR-4: with the default empty CIDR list, no FlightSQL firewall rule exists.
  assert {
    condition     = length(var.flightsql_allowed_cidrs) == 0
    error_message = "default flightsql_allowed_cidrs must be empty"
  }
}

run "default_setup_is_managed_s3_public" {
  command = plan

  assert {
    condition     = length(module.postgres) == 1 && length(module.storage) == 1
    error_message = "defaults must provision Cloud SQL and a GCS bucket"
  }

  assert {
    condition     = length(module.network.psa_connection_ids) == 1
    error_message = "managed PostgreSQL needs the Private Service Access peering"
  }

  assert {
    condition     = length(module.disk) == 0 && length(module.network.nat_ids) == 0
    error_message = "defaults must create neither a data disk nor Cloud NAT"
  }

  assert {
    condition     = contains(keys(google_project_service.apis), "sqladmin.googleapis.com") && contains(keys(google_project_service.apis), "storage.googleapis.com")
    error_message = "defaults must enable the Cloud SQL and Storage APIs"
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
    error_message = "local modes must not provision Cloud SQL or a bucket"
  }

  assert {
    condition     = length(module.network.psa_connection_ids) == 0
    error_message = "local PostgreSQL needs no Private Service Access"
  }

  assert {
    condition     = length(module.disk) == 1 && length(random_password.local_pg) == 1
    error_message = "local modes need the persistent data disk and a local PostgreSQL password"
  }

  assert {
    condition     = keys(google_project_service.apis) == ["compute.googleapis.com"]
    error_message = "local modes enable only the Compute API"
  }
}

run "local_postgres_alone_keeps_bucket" {
  command = plan

  variables {
    postgres_mode = "local"
  }

  assert {
    condition     = length(module.postgres) == 0 && length(module.storage) == 1 && length(module.disk) == 1
    error_message = "postgres_mode = local with GCS storage: bucket kept, data disk for PostgreSQL"
  }
}

run "private_network_adds_nat" {
  command = plan

  variables {
    network_mode = "private"
  }

  assert {
    condition     = length(module.network.nat_ids) == 1
    error_message = "private mode needs Cloud NAT for egress"
  }

  assert {
    condition     = output.manager_public_ip == null
    error_message = "private mode must not reserve a static external address"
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
