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

run "release_defaults" {
  command = plan

  assert {
    condition     = kubernetes_namespace_v1.qod.metadata[0].labels["pod-security.kubernetes.io/enforce"] == "baseline"
    error_message = "the QoD namespace enforces the baseline Pod Security level"
  }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).replicaCount == 2
    error_message = "two managers by default (HA)"
  }

  assert {
    condition     = helm_release.qod.version == "0.16.1" && helm_release.qod.chart == "quack-on-demand"
    error_message = "the release pins the chart to qod_version"
  }

  assert {
    condition = (
      yamldecode(helm_release.qod.values[0]).quack.tls.enabled &&
      yamldecode(helm_release.qod.values[0]).flightsql.tls.enabled &&
      yamldecode(helm_release.qod.values[0]).flightsql.tls.existingSecret == "qod-tls"
    )
    error_message = "Flight SQL and Quack both serve TLS from the qod-tls Secret"
  }

  assert {
    condition     = length(tls_self_signed_cert.qod) == 1
    error_message = "self-signed mode generates one certificate for every manager"
  }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).networkPolicy.enabled
    error_message = "the chart's NetworkPolicies are on"
  }

  assert {
    condition     = length(yamldecode(helm_release.qod.values[0]).networkPolicy.ingressFrom) == 1
    error_message = "without telemetry, the chart's ingress admits only pods labelled as QoD clients (never an empty list, which means everyone)"
  }

  assert {
    condition = (
      !strcontains(helm_release.qod.values[0], "pg-password-for-tests") &&
      !strcontains(helm_release.qod.values[0], "s3-secret-for-tests") &&
      !strcontains(helm_release.qod.values[0], "admin-password-for-tests")
    )
    error_message = "no secret value may appear in Helm values"
  }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).s3.existingSecret == "qod-s3"
    error_message = "S3 keys reach the chart through the qod-s3 Secret"
  }

  assert {
    condition     = kubernetes_limit_range_v1.query_defaults.spec[0].limit[0].default_request["memory"] == "8Gi"
    error_message = "query pods without requests get the default memory request"
  }
}

run "pod_identity_has_no_s3_secret" {
  command = plan

  variables {
    s3_access_key = ""
    s3_secret_key = ""
  }

  assert {
    condition     = length(kubernetes_secret_v1.s3) == 0 && !can(yamldecode(helm_release.qod.values[0]).s3.existingSecret)
    error_message = "without keys, no S3 Secret: query pods use their credential chain"
  }
}

run "provided_tls_skips_generation" {
  command = plan

  variables {
    tls_mode     = "provided"
    tls_cert_pem = "-----BEGIN CERTIFICATE-----\ntest\n-----END CERTIFICATE-----\n"
    tls_key_pem  = "-----BEGIN PRIVATE KEY-----\ntest\n-----END PRIVATE KEY-----\n"
  }

  assert {
    condition     = length(tls_self_signed_cert.qod) == 0 && length(tls_private_key.qod) == 0
    error_message = "provided mode generates nothing"
  }
}

run "extra_egress_reaches_the_chart" {
  command = plan

  variables {
    extra_egress = [{
      port             = 8333
      namespace_labels = { "kubernetes.io/metadata.name" = "qod-data" }
      pod_labels       = { "app.kubernetes.io/name" = "seaweedfs" }
    }]
  }

  assert {
    condition     = yamldecode(helm_release.qod.values[0]).networkPolicy.extraEgress[0].ports[0].port == 8333
    error_message = "extra_egress is appended to the chart's query pod policy"
  }
}
