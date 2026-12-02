mock_provider "ovh" {}

variables {
  service_name         = "0123456789abcdef0123456789abcdef"
  region               = "GRA9"
  name                 = "test"
  plan                 = "essential"
  flavor               = "db1-15"
  pg_version           = "16"
  deletion_protection  = false
  port_override        = 0
  network_openstack_id = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
  subnet_id            = "44444444-5555-6666-7777-888888888888"
}

run "no_ip_restrictions_by_default" {
  command = plan

  assert {
    condition     = length(ovh_cloud_project_database.pg.ip_restrictions) == 0
    error_message = "without ip_restrictions the cluster's list is left alone (the fleet and single-node stacks)"
  }
}

run "ip_restrictions_reach_the_cluster" {
  command = plan

  variables {
    ip_restrictions = ["192.168.144.0/24"]
  }

  assert {
    condition     = [for r in ovh_cloud_project_database.pg.ip_restrictions : r.ip] == ["192.168.144.0/24"]
    error_message = "each CIDR becomes an ip_restrictions entry"
  }
}

run "ip_restrictions_must_be_cidrs" {
  command = plan

  variables {
    ip_restrictions = ["192.168.144.7"]
  }

  expect_failures = [var.ip_restrictions]
}

run "admin_password_is_reset_at_creation" {
  command = plan

  assert {
    condition     = ovh_cloud_project_database_postgresql_user.admin.name == "avnadmin" && ovh_cloud_project_database_postgresql_user.admin.password_reset != null && ovh_cloud_project_database_postgresql_user.admin.password_reset != ""
    error_message = "the provider sets avnadmin's password only when password_reset changes: without it the password output is empty"
  }
}
