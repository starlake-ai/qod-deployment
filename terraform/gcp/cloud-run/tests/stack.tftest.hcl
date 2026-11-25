mock_provider "google" {
  mock_data "google_project" {
    defaults = { number = "123456789012" }
  }
}

mock_provider "random" {}

variables {
  project        = "test-project"
  admin_password = "a-long-test-password"
}

run "one_always_on_gen2_instance" {
  command = plan

  assert {
    condition     = google_cloud_run_v2_service.qod.template[0].scaling[0].min_instance_count == 1 && google_cloud_run_v2_service.qod.template[0].scaling[0].max_instance_count == 1
    error_message = "the service must run exactly one instance"
  }

  assert {
    condition     = google_cloud_run_v2_service.qod.template[0].execution_environment == "EXECUTION_ENVIRONMENT_GEN2"
    error_message = "the ephemeral disk needs the gen2 execution environment"
  }

  assert {
    condition     = alltrue([for c in google_cloud_run_v2_service.qod.template[0].containers : c.resources[0].cpu_idle == false])
    error_message = "CPU must stay allocated between requests (the nodes and heartbeats run in the background)"
  }
}

run "edge_sidecar_owns_the_h2c_port" {
  command = plan

  assert {
    condition     = [for c in google_cloud_run_v2_service.qod.template[0].containers : c.name if length(c.ports) > 0] == ["edge"]
    error_message = "only the HAProxy edge may hold the ingress port"
  }

  assert {
    condition     = one([for c in google_cloud_run_v2_service.qod.template[0].containers : c.ports[0].name if c.name == "edge"]) == "h2c"
    error_message = "the ingress port must be h2c: FlightSQL is gRPC and needs HTTP/2 end to end"
  }

  assert {
    condition     = one([for c in google_cloud_run_v2_service.qod.template[0].containers : c.depends_on if c.name == "edge"]) == tolist(["qod"])
    error_message = "the edge must wait for the manager's startup probe"
  }
}

run "edge_config_routes_three_protocols" {
  command = plan

  assert {
    condition     = strcontains(local.secrets["haproxy-cfg"], "use_backend flightsql if is_grpc") && strcontains(local.secrets["haproxy-cfg"], "server qod 127.0.0.1:31338 proto h2")
    error_message = "gRPC must reach the FlightSQL edge over h2c"
  }

  assert {
    condition     = strcontains(local.secrets["haproxy-cfg"], "path_beg /quack") && strcontains(local.secrets["haproxy-cfg"], "server qod 127.0.0.1:9494")
    error_message = "the Quack wire must reach the front door on 9494"
  }

  assert {
    condition     = strcontains(local.secrets["haproxy-cfg"], "default_backend rest") && strcontains(local.secrets["haproxy-cfg"], "bind :8080 proto h2")
    error_message = "everything else must reach REST, and the edge must accept h2c on 8080"
  }
}

run "tls_terminated_by_cloud_run" {
  command = plan

  assert {
    condition     = local.plain_env["PROXY_TLS_ENABLED"] == "false" && local.plain_env["QOD_QUACK_TLS_ENABLED"] == "false"
    error_message = "behind Cloud Run's TLS the manager must speak cleartext to the sidecar"
  }

  assert {
    condition     = output.flightsql_uri == "grpc+tls://qod-123456789012.europe-west1.run.app:443"
    error_message = "clients connect over TLS on 443 to the deterministic run.app host"
  }
}

run "secrets_never_plain_env" {
  command = plan

  assert {
    condition     = length(setintersection(keys(local.plain_env), ["QOD_ADMIN_PASSWORD", "QOD_PG_PASSWORD", "QOD_S3_SECRET_ACCESS_KEY", "QOD_SESSION_JWT_SECRET"])) == 0
    error_message = "secrets must come from Secret Manager, not plain env"
  }

  assert {
    condition     = length(google_secret_manager_secret_iam_member.run) == length(local.secrets)
    error_message = "the service account must read every secret it mounts"
  }
}

run "spill_on_ephemeral_disk" {
  command = plan

  variables {
    scratch_disk_gb = 50
    memory_gib      = 8
  }

  assert {
    condition     = one([for v in google_cloud_run_v2_service.qod.template[0].volumes : v.empty_dir[0] if v.name == "scratch"]).medium == "DISK"
    error_message = "the scratch volume must be a disk, not memory"
  }

  assert {
    condition     = one([for v in google_cloud_run_v2_service.qod.template[0].volumes : v.empty_dir[0] if v.name == "scratch"]).size_limit == "50Gi"
    error_message = "scratch_disk_gb must size the disk"
  }

  assert {
    condition     = local.plain_env["dbInitSql"] == "SET memory_limit='4096MiB'; SET temp_directory='/duckdb-tmp';"
    error_message = "DuckDB gets half the container memory and spills to the disk"
  }
}

run "internal_ingress" {
  command = plan

  variables {
    ingress = "internal"
  }

  assert {
    condition     = google_cloud_run_v2_service.qod.ingress == "INGRESS_TRAFFIC_INTERNAL_ONLY"
    error_message = "ingress = internal must map to INGRESS_TRAFFIC_INTERNAL_ONLY"
  }
}

run "bucket_name_generated_by_default" {
  command = plan

  assert {
    condition     = startswith(module.storage.bucket, "qod-ducklake-")
    error_message = "an empty bucket_name must generate <name_prefix>-ducklake-<hex>"
  }
}

run "bucket_name_override" {
  command = plan

  variables {
    bucket_name = "acme-analytics-lake"
  }

  assert {
    condition     = module.storage.bucket == "acme-analytics-lake" && local.plain_env["QOD_DUCKLAKE_DATA_PATH"] == "gs://acme-analytics-lake/qod"
    error_message = "bucket_name must name the bucket and the DuckLake data path"
  }
}

run "rejects_invalid_bucket_name" {
  command = plan

  variables {
    bucket_name = "Bad_Name."
  }

  expect_failures = [var.bucket_name]
}

run "rejects_default_admin_password" {
  command = plan

  variables {
    admin_password = "admin"
  }

  expect_failures = [var.admin_password]
}

run "rejects_cpu_over_the_instance_cap" {
  command = plan

  variables {
    cpu = 8
  }

  expect_failures = [var.cpu]
}
