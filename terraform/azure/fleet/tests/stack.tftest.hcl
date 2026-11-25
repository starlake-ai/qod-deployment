mock_provider "azurerm" {}

mock_provider "random" {}

variables {
  operator_cidr = "203.0.113.4/32"
  # azurerm parses the key even under mocks: a real-format (throwaway) key.
  ssh_public_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIN2o39s30GQkkZsk9UJ7GEkwp8lLQoG9g1LbF0dEcXAN qod-test"
  admin_password = "a-long-enough-password"
}

run "default_fleet_is_three_vms_two_managers_public_lb" {
  command = plan

  assert {
    condition     = length(tls_self_signed_cert.fleet) == 1
    error_message = "self-signed mode must generate one certificate for every manager, so DuckDB can pin it"
  }

  assert {
    condition     = contains(module.network.nsg_rule_names, "deny-vnet-inbound") && contains(module.network.nsg_rule_names, "vm-subnet-internal")
    error_message = "the NSG must override AllowVnetInBound and open the fleet ports to the VM subnet only"
  }

  assert {
    condition     = length(output.worker_ips) == 3 && length(output.manager_ips) == 2
    error_message = "defaults: 3 VMs, the first 2 also managers"
  }

  assert {
    condition     = output.manager_ips == ["10.42.1.10", "10.42.1.11"] && output.worker_ips[2] == "10.42.1.12"
    error_message = "VM i must get .(10 + i) of the VM subnet, managers first"
  }

  assert {
    condition     = length(module.lb.public_ip_ids) == 1
    error_message = "public mode: the load balancer has a public frontend"
  }

  assert {
    condition     = length(module.network.nat_gateway_ids) == 1
    error_message = "the VMs have no public IP: the NAT gateway must always exist"
  }

  assert {
    condition     = !contains(module.lb.rule_names, "rest") && contains(module.lb.rule_names, "flightsql") && contains(module.lb.rule_names, "duckdb")
    error_message = "default listeners: 31338 and 9494 only, REST/UI closed"
  }

  assert {
    condition     = length(var.flightsql_allowed_cidrs) == 0
    error_message = "default flightsql_allowed_cidrs must be empty (closed)"
  }
}

run "private_mode_uses_internal_frontend" {
  command = plan

  variables {
    network_mode = "private"
  }

  assert {
    condition     = length(module.lb.public_ip_ids) == 0
    error_message = "private mode: no public frontend IP"
  }

  assert {
    condition     = output.lb_address == "10.42.1.6"
    error_message = "private mode: the frontend is the static .6 of the VM subnet"
  }

  assert {
    condition     = length(module.network.nat_gateway_ids) == 1
    error_message = "private mode keeps the NAT gateway"
  }
}

run "rest_ui_public_adds_the_rest_rule" {
  command = plan

  variables {
    rest_ui_public = true
  }

  assert {
    condition     = contains(module.lb.rule_names, "rest")
    error_message = "rest_ui_public must balance 20900"
  }
}

run "as_many_managers_as_workers_is_accepted" {
  command = plan

  variables {
    worker_count  = 2
    manager_count = 2
  }

  assert {
    condition     = length(output.worker_ips) == 2 && length(output.manager_ips) == 2
    error_message = "worker_count = manager_count = 2 must plan"
  }
}

run "rejects_a_single_manager" {
  command = plan

  variables {
    manager_count = 1
  }

  expect_failures = [var.manager_count]
}

run "rejects_more_managers_than_workers" {
  command = plan

  variables {
    worker_count  = 3
    manager_count = 4
  }

  expect_failures = [terraform_data.topology_guard]
}

run "rejects_unpinned_versions" {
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

  expect_failures = [terraform_data.tls_material_guard]
}

run "rejects_bad_network_mode" {
  command = plan

  variables {
    network_mode = "vpn"
  }

  expect_failures = [var.network_mode]
}
