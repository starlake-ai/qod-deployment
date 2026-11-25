mock_provider "google" {}

mock_provider "random" {}

variables {
  project        = "qod-test-project"
  region         = "europe-west1"
  operator_cidr  = "203.0.113.4/32"
  ssh_public_key = "ssh-ed25519 AAAA test"
  admin_password = "a-long-enough-password"
}

run "default_fleet_is_two_managers_of_three_public" {
  command = plan

  assert {
    condition     = length(tls_self_signed_cert.fleet) == 1
    error_message = "self-signed mode must generate one certificate for every manager, so DuckDB can pin it"
  }

  assert {
    condition     = [for t in module.fleet_vm.tags : contains(t, "qod-fleet-manager")] == [true, true, false]
    error_message = "only the manager VMs carry the manager tag"
  }

  assert {
    condition     = join(",", module.fleet_firewall.health_check_target_tags) == "qod-fleet-manager"
    error_message = "health checks and client traffic must reach the load balancer's backends (the managers) only"
  }

  assert {
    condition     = length(output.worker_ips) == 3 && length(output.manager_ips) == 2
    error_message = "defaults: 3 fleet VMs, the first 2 of them managers"
  }

  assert {
    condition     = output.manager_ips == ["10.42.0.10", "10.42.0.11"] && output.worker_ips[2] == "10.42.0.12"
    error_message = "VM i must get host 10+i of the subnet, managers first"
  }

  assert {
    condition     = module.fleet_lb.scheme == "EXTERNAL"
    error_message = "public mode needs an external passthrough load balancer"
  }

  assert {
    condition     = module.fleet_lb.ports == ["31338", "9494"]
    error_message = "by default the load balancer forwards FlightSQL and the DuckDB front door only"
  }

  assert {
    condition     = length(module.network.nat_ids) == 1 && length(module.network.psa_connection_ids) == 1
    error_message = "the fleet always needs Cloud NAT (no external VM IPs) and Private Service Access"
  }

  assert {
    condition     = length(module.fleet_firewall.client_rule_ids) == 0
    error_message = "with no flightsql_allowed_cidrs, no client ingress rule may exist"
  }
}

run "private_mode_uses_an_internal_load_balancer" {
  command = plan

  variables {
    network_mode = "private"
  }

  assert {
    condition     = module.fleet_lb.scheme == "INTERNAL"
    error_message = "private mode needs an internal passthrough load balancer"
  }
}

run "rest_ui_public_adds_the_rest_listener" {
  command = plan

  variables {
    rest_ui_public          = true
    flightsql_allowed_cidrs = ["198.51.100.0/24"]
  }

  assert {
    condition     = contains(module.fleet_lb.ports, "20900")
    error_message = "rest_ui_public must forward 20900 on the load balancer"
  }

  assert {
    condition     = length(module.fleet_firewall.rest_ui_rule_ids) == 1 && length(module.fleet_firewall.client_rule_ids) == 1
    error_message = "rest_ui_public and client CIDRs must each open a firewall rule"
  }
}

run "all_vms_can_be_managers" {
  command = plan

  variables {
    worker_count  = 2
    manager_count = 2
  }

  assert {
    condition     = length(output.manager_ips) == 2 && length(output.worker_ips) == 2
    error_message = "worker_count = manager_count must be accepted"
  }
}

run "rejects_a_single_manager" {
  command = plan

  variables {
    manager_count = 1
  }

  expect_failures = [var.manager_count]
}

run "rejects_more_managers_than_vms" {
  command = plan

  variables {
    worker_count  = 3
    manager_count = 4
  }

  expect_failures = [terraform_data.topology_guard]
}

run "rejects_unpinned_qod_version" {
  command = plan

  variables {
    qod_version = "latest"
  }

  expect_failures = [var.qod_version]
}

run "rejects_unpinned_haproxy_image" {
  command = plan

  variables {
    haproxy_image = "haproxy:3.0"
  }

  expect_failures = [var.haproxy_image]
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

run "rejects_too_few_db_connections" {
  command = plan

  variables {
    db_max_connections = 100
  }

  expect_failures = [var.db_max_connections]
}
