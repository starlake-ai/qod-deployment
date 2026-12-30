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
  admin_password = "a-long-enough-password"
}

run "default_fleet_two_managers_of_three_public_lb" {
  command = plan

  assert {
    condition     = length(tls_self_signed_cert.fleet) == 1
    error_message = "self-signed mode must generate one certificate for every manager, so DuckDB can pin it"
  }

  assert {
    condition     = length(output.worker_ips) == 3 && length(output.manager_ips) == 2
    error_message = "defaults: 3 fleet VMs, the first 2 of them managers"
  }

  assert {
    condition     = output.manager_ips == slice(output.worker_ips, 0, 2)
    error_message = "managers must be the first worker VMs"
  }

  assert {
    condition     = output.lb_internal == false
    error_message = "public mode: internet-facing NLB"
  }

  assert {
    condition     = length(module.network.private_subnet_ids) == 2
    error_message = "VMs need the private subnets behind the NAT gateway"
  }

  assert {
    condition     = module.rds.availability_zone == module.network.private_subnet_azs[0]
    error_message = "the database must be created in the zone of VM 0, the first manager"
  }

  assert {
    condition     = output.lb_client_ports == [31338, 9494]
    error_message = "default listeners: FlightSQL and DuckDB quack: only (REST behind a tunnel)"
  }
}

run "private_mode_uses_internal_lb" {
  command = plan

  variables {
    network_mode = "private"
  }

  assert {
    condition     = output.lb_internal == true
    error_message = "private mode: internal NLB"
  }
}

run "rest_ui_public_adds_listener" {
  command = plan

  variables {
    rest_ui_public = true
  }

  assert {
    condition     = contains(output.lb_client_ports, 20900)
    error_message = "rest_ui_public must add the 20900 listener"
  }
}

run "all_vms_managers_accepted" {
  command = plan

  variables {
    worker_count  = 2
    manager_count = 2
  }

  assert {
    condition     = length(output.manager_ips) == 2 && length(output.worker_ips) == 2
    error_message = "worker_count = manager_count is a valid fleet"
  }
}

run "vpc_cidr_in_allow_lists_is_not_a_duplicate_rule" {
  command = plan

  variables {
    flightsql_allowed_cidrs = ["10.42.0.0/16", "203.0.113.0/24"]
    operator_cidr           = "10.42.0.0/16"
  }

  assert {
    condition     = join(",", module.security.client_rule_cidrs) == "203.0.113.0/24" && module.security.operator_rule_count == 0
    error_message = "a range equal to the VPC CIDR is already covered by the intra rules and must not be added twice"
  }
}

run "rejects_single_manager" {
  command = plan

  variables {
    manager_count = 1
  }

  expect_failures = [var.manager_count]
}

run "rejects_more_managers_than_vms" {
  command = plan

  variables {
    worker_count  = 2
    manager_count = 3
  }

  expect_failures = [terraform_data.guards]
}

run "rejects_unpinned_images" {
  command = plan

  variables {
    qod_version   = "latest"
    haproxy_image = "haproxy:lts"
  }

  expect_failures = [var.qod_version, var.haproxy_image]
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

  expect_failures = [terraform_data.guards]
}
