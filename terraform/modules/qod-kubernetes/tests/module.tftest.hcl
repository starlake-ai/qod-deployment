mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "random" {}
mock_provider "tls" {}

variables {
  postgres          = { host = "pg.example.internal", user = "qod" }
  postgres_password = "pg-password-for-tests"
  data_path         = "s3://qod-test/qod"
  s3                = { endpoint = "http://s3.example.internal:8333", url_style = "path", use_ssl = false }
  s3_access_key     = "AKIATESTKEY"
  s3_secret_key     = "s3-secret-for-tests"
  admin_password    = "admin-password-for-tests"
}

run "rejects_a_bad_cidr" {
  command = plan
  variables { flightsql_allowed_cidrs = ["not-a-cidr"] }
  expect_failures = [var.flightsql_allowed_cidrs]
}

run "rejects_a_short_admin_password" {
  command = plan
  variables { admin_password = "short" }
  expect_failures = [var.admin_password]
}

run "rest_ui_public_needs_operator_cidr" {
  command = plan
  variables { rest_ui_public = true }
  expect_failures = [terraform_data.inputs]
}

run "provided_tls_needs_a_pair" {
  command = plan
  variables { tls_mode = "provided" }
  expect_failures = [terraform_data.inputs]
}

run "s3_keys_go_in_pairs" {
  command = plan
  variables { s3_secret_key = "" }
  expect_failures = [terraform_data.inputs]
}

run "otlp_needs_an_endpoint" {
  command = plan
  variables { telemetry_destination = "otlp" }
  expect_failures = [terraform_data.inputs]
}

run "remote_write_needs_a_url" {
  command = plan
  variables { telemetry_destination = "remote_write" }
  expect_failures = [terraform_data.inputs]
}

run "rejects_an_empty_extra_peer" {
  command = plan
  variables { client_extra_peers = [{}] }
  expect_failures = [var.client_extra_peers]
}
