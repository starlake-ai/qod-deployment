mock_provider "aws" {
  mock_data "aws_availability_zones" {
    defaults = { names = ["eu-west-3a", "eu-west-3b", "eu-west-3c"] }
  }
  mock_data "aws_region" {
    defaults = { name = "eu-west-3" }
  }
  mock_data "aws_ami" {
    defaults = { id = "ami-0123456789abcdef0" }
  }
}

mock_provider "random" {}

variables {
  operator_cidr  = "203.0.113.4/32"
  ssh_public_key = "ssh-ed25519 AAAA test"
  admin_password = "a-long-test-password"
}

run "public_defaults_close_flightsql_and_rest" {
  command = plan

  assert {
    condition     = length([for r in module.security.ingress_rules : r if contains(["20900", "31338"], tostring(r.from_port))]) == 0
    error_message = "with no allow-list and rest_ui_public = false, 20900 and 31338 must be closed"
  }
}

run "public_allow_lists_open_only_listed_ranges" {
  command = plan

  variables {
    flightsql_allowed_cidrs = ["198.51.100.0/24"]
    rest_ui_public          = true
  }

  assert {
    condition     = alltrue([for r in module.security.ingress_rules : join(",", r.cidr_blocks) == (tostring(r.from_port) == "31338" ? "198.51.100.0/24" : "203.0.113.4/32")])
    error_message = "FlightSQL must open to flightsql_allowed_cidrs only, REST/UI and SSH to operator_cidr only"
  }

  assert {
    condition     = !contains(flatten([for r in module.security.ingress_rules : r.cidr_blocks]), "0.0.0.0/0")
    error_message = "nothing may be open to the whole internet"
  }
}

run "rejects_default_admin_password" {
  command = plan

  variables {
    admin_password = "admin"
  }

  expect_failures = [var.admin_password]
}

run "instance_requires_imdsv2" {
  command = plan

  assert {
    condition     = module.instance.metadata_http_tokens == "required"
    error_message = "the instance must require IMDSv2"
  }
}

run "default_setup_is_managed_s3_public" {
  command = plan

  assert {
    condition     = length(module.rds) == 1 && length(module.s3) == 1
    error_message = "defaults must provision RDS and an S3 bucket"
  }

  assert {
    condition     = length(module.data_volume) == 0
    error_message = "no data volume without a local mode"
  }

  assert {
    condition     = length(module.network.private_subnet_ids) == 0
    error_message = "public mode keeps the public-only layout (no NAT gateway)"
  }
}

run "local_setup_drops_managed_services" {
  command = plan

  variables {
    postgres_mode    = "local"
    ducklake_storage = "local"
  }

  assert {
    condition     = length(module.rds) == 0 && length(module.s3) == 0
    error_message = "local modes must not provision RDS or a bucket"
  }

  assert {
    condition     = length(module.data_volume) == 1 && length(random_password.local_pg) == 1
    error_message = "local modes need the EBS data volume and a local PostgreSQL password"
  }
}

run "private_network_uses_private_subnet" {
  command = plan

  variables {
    network_mode = "private"
  }

  assert {
    condition     = length(module.network.private_subnet_ids) == 2
    error_message = "private mode needs the private subnets behind the NAT gateway"
  }

  assert {
    condition     = output.manager_public_ip == null
    error_message = "private mode must not allocate an Elastic IP"
  }
}

run "rejects_removed_nvme_storage" {
  command = plan

  variables {
    ducklake_storage = "nvme"
  }

  expect_failures = [var.ducklake_storage]
}

run "rejects_run_jar_modes" {
  command = plan

  variables {
    qod_version = "BUILD"
  }

  expect_failures = [var.qod_version]
}
