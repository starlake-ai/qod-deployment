mock_provider "ovh" {
  mock_resource "ovh_cloud_project_database" {
    defaults = {
      endpoints = [{
        component = "postgresql"
        domain    = "pg-mock.database.cloud.ovh.net"
        port      = 20184
        path      = ""
        scheme    = "postgresql"
        ssl       = true
        ssl_mode  = "require"
        uri       = ""
      }]
    }
  }
  mock_resource "ovh_cloud_project_network_private" {
    defaults = {
      regions_openstack_ids = { GRA11 = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" }
    }
  }
}

mock_provider "openstack" {}

mock_provider "random" {}

variables {
  service_name   = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  region         = "GRA11"
  operator_cidr  = "203.0.113.4/32"
  ssh_public_key = "ssh-ed25519 AAAA test"
  admin_password = "a-long-enough-password"
}

run "defaults_close_flightsql" {
  command = plan

  # SR-4: with the default empty CIDR list, no FlightSQL ingress rule exists.
  assert {
    condition     = length(var.flightsql_allowed_cidrs) == 0
    error_message = "default flightsql_allowed_cidrs must be empty"
  }
}

# command = apply (mocked): the port comes from a computed endpoint attribute,
# which is unknown at plan time; the mock apply fills in the defaults above.
#
# Targeted at module.postgres (and its module.network dependency) only: the
# openstack provider cannot mock openstack_compute_instance_v2.network here
# (a legacy SDKv2 block-typed list attribute, not a plain computed
# attribute). Terraform's mock/override machinery fails to convert an HCL
# list-of-objects literal into that attribute's type ("expected an object
# type ... found tuple") whenever the block is configured in main.tf, and
# silently mocks it to an empty list when it is not configured -- either way
# module.instance's local.public_ip = [for a in network : ... if
# a.name=="Ext-Net"][0] then errors on empty/malformed data. That resource
# is unrelated to FR-3/FR-4 (PostgreSQL host/port derivation), so this run
# targets only what it needs to prove, sidestepping the unrelated mocking
# limitation instead of masking it with fabricated instance data.
run "port_is_derived_not_5432" {
  command = apply

  plan_options {
    target = [module.postgres]
  }

  assert {
    condition     = output.pg_port == 20184
    error_message = "FR-4: pg_port must be the cluster endpoint's port, never a hardcoded 5432"
  }

  assert {
    condition     = output.pg_host == "pg-mock.database.cloud.ovh.net"
    error_message = "FR-3: pg_host must be the endpoint domain (DNS name), never an IP"
  }
}

run "rejects_unpinned_version" {
  command = plan

  variables {
    qod_version = "latest"
  }

  expect_failures = [var.qod_version]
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

# --- Setup options -----------------------------------------------------------

run "default_setup_is_managed_s3_public" {
  command = plan

  assert {
    condition     = length(module.postgres) == 1 && length(module.s3) == 1
    error_message = "defaults must provision managed PostgreSQL and an S3 bucket"
  }

  assert {
    condition     = length(module.volume) == 0
    error_message = "no data volume without a local mode"
  }

  assert {
    condition     = length(module.network.gateway_ids) == 0
    error_message = "public mode must not create a Public Cloud Gateway"
  }
}

run "local_setup_drops_managed_services" {
  command = plan

  variables {
    postgres_mode    = "local"
    ducklake_storage = "local"
  }

  assert {
    condition     = length(module.postgres) == 0 && length(module.s3) == 0
    error_message = "local modes must not provision managed PostgreSQL or a bucket"
  }

  assert {
    condition     = length(module.volume) == 1
    error_message = "local modes need the persistent data volume"
  }

  assert {
    condition     = length(random_password.local_pg) == 1
    error_message = "local PostgreSQL needs a generated password"
  }
}

run "local_postgres_alone_keeps_s3" {
  command = plan

  variables {
    postgres_mode = "local"
  }

  assert {
    condition     = length(module.postgres) == 0 && length(module.s3) == 1 && length(module.volume) == 1
    error_message = "postgres_mode = local with S3 storage: bucket kept, data volume for PostgreSQL"
  }
}

run "private_network_adds_gateway" {
  command = plan

  variables {
    network_mode = "private"
  }

  assert {
    condition     = length(module.network.gateway_ids) == 1
    error_message = "private mode needs a Public Cloud Gateway for egress"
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

run "rejects_unpinned_postgres_image" {
  command = plan

  variables {
    local_postgres_image = "postgres:latest"
  }

  expect_failures = [var.local_postgres_image]
}
