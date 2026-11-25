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

mock_provider "openstack" {
  mock_data "openstack_lb_flavor_v2" {
    defaults = { flavor_id = "11111111-2222-3333-4444-555555555555" }
  }
}

mock_provider "random" {}

variables {
  service_name   = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  region         = "GRA11"
  operator_cidr  = "203.0.113.4/32"
  ssh_public_key = "ssh-ed25519 AAAA test"
  admin_password = "a-long-enough-password"
}

run "default_fleet" {
  command = plan

  assert {
    condition     = length(tls_self_signed_cert.fleet) == 1
    error_message = "self-signed mode must generate one certificate for every manager, so DuckDB can pin it"
  }

  assert {
    condition     = length(module.vms.names) == 3
    error_message = "default fleet has 3 VMs"
  }

  assert {
    condition     = length(output.manager_ips) == 2 && output.manager_ips[0] == "10.43.0.10" && output.manager_ips[1] == "10.43.0.11"
    error_message = "the first 2 VMs are the managers, on fixed addresses"
  }

  assert {
    condition     = length(module.network.gateway_ids) == 1
    error_message = "the fleet always egresses through a Public Cloud Gateway"
  }

  assert {
    condition     = length(module.lb.listener_ports) == 1 && module.lb.listener_ports["ssh"] == 22
    error_message = "with no client range only the SSH listener exists (FlightSQL closed by default)"
  }

  assert {
    condition     = module.lb.ssh_members == { "10.43.0.10" = false, "10.43.0.11" = true }
    error_message = "SSH goes to manager 0, with the other managers as backup members"
  }
}

run "client_listeners_with_ranges" {
  command = plan

  variables {
    flightsql_allowed_cidrs = ["198.51.100.0/24"]
  }

  assert {
    condition     = module.lb.listener_ports["flightsql"] == 31338 && module.lb.listener_ports["duckdb"] == 9494
    error_message = "a client range opens the FlightSQL and DuckDB listeners"
  }

  assert {
    condition     = !contains(keys(module.lb.listener_ports), "rest")
    error_message = "REST stays closed unless rest_ui_public"
  }
}

run "rest_ui_public_adds_listener" {
  command = plan

  variables {
    rest_ui_public = true
  }

  assert {
    condition     = module.lb.listener_ports["rest"] == 20900
    error_message = "rest_ui_public adds the 20900 listener"
  }
}

run "private_mode_has_no_floating_ip" {
  command = plan

  variables {
    network_mode = "private"
  }

  assert {
    condition     = output.lb_address == "10.43.0.5"
    error_message = "private mode exposes only the load balancer's private VIP"
  }
}

run "equal_counts_accepted" {
  command = plan

  variables {
    worker_count  = 2
    manager_count = 2
  }

  assert {
    condition     = length(module.vms.names) == 2 && length(output.manager_ips) == 2
    error_message = "every VM may be a manager"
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
    worker_count  = 3
    manager_count = 4
  }

  expect_failures = [terraform_data.fleet_size_guard]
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

  expect_failures = [terraform_data.tls_material_guard]
}

run "rejects_bad_network_mode" {
  command = plan

  variables {
    network_mode = "vpn"
  }

  expect_failures = [var.network_mode]
}
