mock_provider "ovh" {}
mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "random" {}
mock_provider "tls" {}
mock_provider "time" {}

variables {
  service_name = "0123456789abcdef0123456789abcdef"
}

# --- Inputs and cross-variable checks ---------------------------------------------

run "service_name_is_a_project_id" {
  command = plan

  variables {
    service_name = "my-project"
  }

  expect_failures = [var.service_name]
}

run "s3_region_lower_case" {
  command = plan

  variables {
    s3_region = "GRA"
  }

  expect_failures = [var.s3_region]
}

run "flex_query_flavor_refused" {
  command = plan

  variables {
    query_pool = { flavor = "b3-64-flex" }
  }

  expect_failures = [var.query_pool]
}

run "iops_query_flavor_refused" {
  command = plan

  variables {
    query_pool = { flavor = "i1-45" }
  }

  expect_failures = [var.query_pool]
}

run "network_cidr_clear_of_mks_ranges" {
  command = plan

  variables {
    network_cidr = "10.3.0.0/24"
  }

  expect_failures = [var.network_cidr]
}

run "lb_snat_cidrs_must_be_cidrs" {
  command = plan

  variables {
    lb_snat_cidrs = ["203.0.113.9"]
  }

  expect_failures = [var.lb_snat_cidrs]
}

run "standard_plan_refused_in_a_free_region" {
  command = plan

  variables {
    plan = "standard"
  }

  expect_failures = [terraform_data.inputs]
}

run "free_plan_refused_in_a_standard_region" {
  command = plan

  variables {
    region    = "RBX-A"
    s3_region = "rbx"
  }

  expect_failures = [terraform_data.inputs]
}

run "multi_az_region_needs_a_zone" {
  command = plan

  variables {
    region    = "EU-WEST-PAR"
    plan      = "standard"
    s3_region = "eu-west-par"
  }

  expect_failures = [terraform_data.inputs]
}

run "zone_refused_in_a_1az_region" {
  command = plan

  variables {
    availability_zone = "gra9-a"
  }

  expect_failures = [terraform_data.inputs]
}

run "high_performance_refused_in_3az_regions" {
  command = plan

  variables {
    region              = "EU-WEST-PAR"
    plan                = "standard"
    availability_zone   = "eu-west-par-a"
    s3_region           = "eu-west-par"
    object_storage_tier = "high_performance"
  }

  expect_failures = [terraform_data.inputs]
}

run "ldp_needs_its_token" {
  command = plan

  variables {
    telemetry_ldp = { host = "gra1.logs.ovh.com" }
  }

  expect_failures = [terraform_data.inputs]
}

run "ldp_token_needs_its_input" {
  command = plan

  variables {
    telemetry_ldp_token = "token-for-tests"
  }

  expect_failures = [terraform_data.inputs]
}

run "ldp_only_with_ovh_telemetry" {
  command = plan

  variables {
    telemetry_destination = "none"
    telemetry_ldp         = { host = "gra1.logs.ovh.com" }
    telemetry_ldp_token   = "token-for-tests"
  }

  expect_failures = [terraform_data.inputs]
}

run "ldp_on_its_syslog_port" {
  command = plan

  variables {
    telemetry_ldp       = { host = "gra1.logs.ovh.com" }
    telemetry_ldp_token = "token-for-tests"
  }

  assert {
    condition     = var.telemetry_ldp.port == 6514
    error_message = "LDP's RFC 5424 syslog TLS port by default"
  }
}
