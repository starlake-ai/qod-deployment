# quack-on-demand on Cloud Run: one always-on instance running the manager
# and its local DuckDB nodes, behind an HAProxy sidecar that splits Cloud
# Run's single HTTPS port between FlightSQL, Quack and REST/UI. Cloud Run's
# disks do not outlive an instance, so the catalog lives in Cloud SQL and the
# DuckLake data in GCS: this stack is the single node's s3 + managed setup.

locals {
  name = var.name_prefix

  edge_port    = 8080
  scratch_path = "/duckdb-tmp"
  # DuckDB's share of the QoD container's memory (dbInitSql memory_limit).
  duck_mem_mb = floor(var.memory_gib * 1024 * var.duckdb_memory_fraction)

  # Cloud Run's deterministic URL. Known before the service exists, so the
  # manager can be told its own public address (OIDC redirects, links).
  public_url  = "https://${local.name}-${data.google_project.this.number}.${var.region}.run.app"
  public_host = trimprefix(local.public_url, "https://")

  services = toset([
    "run.googleapis.com",
    "compute.googleapis.com",
    "sqladmin.googleapis.com",
    "servicenetworking.googleapis.com",
    "secretmanager.googleapis.com",
    "storage.googleapis.com",
    "iam.googleapis.com",
  ])

  # Secrets reach the container through Secret Manager, never as plain env.
  secrets = {
    admin-password     = var.admin_password
    pg-password        = module.postgres.password
    hmac-secret        = module.storage.secret
    session-jwt-secret = random_password.jwt_secret.result
    # Not a secret, but Secret Manager is how Cloud Run mounts a file.
    haproxy-cfg = templatefile("${path.module}/templates/haproxy.cfg.tftpl", {
      port        = local.edge_port
      timeout_sec = var.request_timeout_sec
    })
  }
  secret_env = {
    QOD_ADMIN_PASSWORD       = "admin-password"
    QOD_PG_PASSWORD          = "pg-password"
    QOD_S3_SECRET_ACCESS_KEY = "hmac-secret"
    QOD_SESSION_JWT_SECRET   = "session-jwt-secret"
  }

  plain_env = {
    QOD_PG_HOST     = module.postgres.host
    QOD_PG_PORT     = tostring(module.postgres.port)
    QOD_PG_USER     = module.postgres.username
    QOD_PG_DBNAME   = "qod"
    QOD_PG_SCHEMA   = "main"
    QOD_PG_ADMIN_DB = "postgres"
    PG_ADMIN_DB     = "postgres"

    # GCS through its S3-compatible XML API, with the bucket-scoped HMAC key.
    QOD_DUCKLAKE_DATA_PATH = "gs://${module.storage.bucket}/qod"
    QOD_S3_ENDPOINT        = "https://storage.googleapis.com"
    QOD_S3_REGION          = "auto"
    QOD_S3_URL_STYLE       = "path"
    QOD_S3_USE_SSL         = "true"
    QOD_S3_ACCESS_KEY_ID   = module.storage.access_id

    QOD_ADMIN_USERNAME         = var.admin_username
    QOD_MAINT_ENABLED          = tostring(var.maintenance_enabled)
    QOD_MAINT_MIN_INTERVAL_MIN = tostring(var.maintenance_min_interval_min)
    QOD_MGMT_PUBLIC_BASE_URL   = local.public_url

    # Cloud Run terminates TLS: the edge and the Quack front door speak
    # cleartext to the sidecar on 127.0.0.1.
    PROXY_TLS_ENABLED     = "false"
    QOD_QUACK_ENABLED     = "true"
    QOD_QUACK_TLS_ENABLED = "false"

    # Spill on the ephemeral disk, not the in-memory container filesystem.
    TEMP_DIR  = local.scratch_path
    dbInitSql = "SET memory_limit='${local.duck_mem_mb}MiB'; SET temp_directory='${local.scratch_path}';"
  }
}

data "google_project" "this" {}

# Left enabled on destroy: other workloads in the project may use them.
resource "google_project_service" "apis" {
  for_each           = local.services
  service            = each.value
  disable_on_destroy = false
}

# --- Network: a subnet for Direct VPC egress, peered with Cloud SQL ------------

resource "google_compute_network" "vpc" {
  name                    = "${local.name}-vpc"
  auto_create_subnetworks = false

  depends_on = [google_project_service.apis]
}

# The service's egress interface draws its addresses from this subnet. No
# firewall rule is needed: nothing connects INTO the VPC, and the default
# egress rule lets the service reach Cloud SQL.
resource "google_compute_subnetwork" "subnet" {
  name                     = "${local.name}-subnet"
  region                   = var.region
  network                  = google_compute_network.vpc.id
  ip_cidr_range            = var.subnet_cidr
  private_ip_google_access = true
}

# Cloud SQL private IP lives in a Google-managed VPC peered with this one.
resource "google_compute_global_address" "psa" {
  name          = "${local.name}-psa"
  purpose       = "VPC_PEERING"
  address_type  = "INTERNAL"
  prefix_length = 16
  network       = google_compute_network.vpc.id
}

resource "google_service_networking_connection" "psa" {
  network                 = google_compute_network.vpc.id
  service                 = "servicenetworking.googleapis.com"
  reserved_peering_ranges = [google_compute_global_address.psa.name]
  # ABANDON on destroy: right after Cloud SQL is deleted, Google still counts
  # it as a producer and refuses to remove the peering for several minutes.
  # The peering goes away with the VPC.
  deletion_policy = "ABANDON"
}

# --- Catalog and data -------------------------------------------------------------

module "postgres" {
  source              = "../modules/postgres"
  name                = local.name
  region              = var.region
  tier                = var.db_tier
  disk_size_gb        = var.db_disk_size_gb
  deletion_protection = var.db_deletion_protection
  private_network     = google_compute_network.vpc.id

  depends_on = [google_service_networking_connection.psa, google_project_service.apis]
}

module "storage" {
  source      = "../modules/storage"
  name        = local.name
  region      = var.region
  bucket_name = var.bucket_name

  depends_on = [google_project_service.apis]
}

resource "random_password" "jwt_secret" {
  length  = 48
  special = false
}

# --- Secrets ------------------------------------------------------------------------

resource "google_secret_manager_secret" "s" {
  for_each  = toset(keys(local.secrets))
  secret_id = "${local.name}-${each.key}"

  replication {
    auto {}
  }

  depends_on = [google_project_service.apis]
}

resource "google_secret_manager_secret_version" "s" {
  for_each    = toset(keys(local.secrets))
  secret      = google_secret_manager_secret.s[each.key].id
  secret_data = local.secrets[each.key]
}

# --- Service identity ---------------------------------------------------------------
# The service runs as its own account, which can read its secrets and nothing
# else: GCS is reached with the storage module's HMAC key, Cloud SQL with a
# password over the private IP.
resource "google_service_account" "run" {
  account_id   = "${local.name}-run"
  display_name = "${local.name} Cloud Run service (terraform-managed)"

  depends_on = [google_project_service.apis]
}

resource "google_secret_manager_secret_iam_member" "run" {
  for_each  = toset(keys(local.secrets))
  secret_id = google_secret_manager_secret.s[each.key].id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.run.email}"
}

# --- The service ----------------------------------------------------------------------

resource "google_cloud_run_v2_service" "qod" {
  name     = local.name
  location = var.region
  ingress = {
    "all"                               = "INGRESS_TRAFFIC_ALL"
    "internal"                          = "INGRESS_TRAFFIC_INTERNAL_ONLY"
    "internal-and-cloud-load-balancing" = "INGRESS_TRAFFIC_INTERNAL_LOAD_BALANCER"
  }[var.ingress]
  deletion_protection = var.service_deletion_protection
  # QoD authenticates every caller itself (password, session, personal
  # access token). Cloud Run's IAM check would demand a Google identity token
  # in the same Authorization header the FlightSQL and Quack clients use.
  invoker_iam_disabled = true

  template {
    service_account                  = google_service_account.run.email
    execution_environment            = "EXECUTION_ENVIRONMENT_GEN2"
    timeout                          = "${var.request_timeout_sec}s"
    max_instance_request_concurrency = 1000
    session_affinity                 = true

    # Exactly one instance: the manager owns its local nodes, and QoD without
    # HA expects a single manager per control plane. A new revision still
    # starts before the old one stops: see "Rollouts" in the README.
    scaling {
      min_instance_count = 1
      max_instance_count = 1
    }

    vpc_access {
      egress = "PRIVATE_RANGES_ONLY"
      network_interfaces {
        network    = google_compute_network.vpc.id
        subnetwork = google_compute_subnetwork.subnet.id
      }
    }

    # The ingress container: HAProxy on the service port, speaking h2c.
    containers {
      name       = "edge"
      image      = var.haproxy_image
      args       = ["haproxy", "-W", "-db", "-f", "/etc/qod-edge/haproxy.cfg"]
      depends_on = ["qod"]

      ports {
        name           = "h2c"
        container_port = local.edge_port
      }

      resources {
        limits = {
          cpu    = "1"
          memory = "512Mi"
        }
        cpu_idle = false
      }

      volume_mounts {
        name       = "edge-config"
        mount_path = "/etc/qod-edge"
      }
    }

    containers {
      name  = "qod"
      image = "${var.qod_image}:${var.qod_version}"

      resources {
        limits = {
          cpu    = tostring(var.cpu)
          memory = "${var.memory_gib}Gi"
        }
        # Always-allocated CPU (instance-based billing): the nodes, the
        # maintenance scheduler and the heartbeats run between requests.
        cpu_idle          = false
        startup_cpu_boost = true
      }

      dynamic "env" {
        for_each = local.plain_env
        content {
          name  = env.key
          value = env.value
        }
      }

      dynamic "env" {
        for_each = local.secret_env
        content {
          name = env.key
          value_source {
            secret_key_ref {
              secret  = google_secret_manager_secret.s[env.value].secret_id
              version = google_secret_manager_secret_version.s[env.value].version
            }
          }
        }
      }

      volume_mounts {
        name       = "scratch"
        mount_path = local.scratch_path
      }

      # Gates the sidecar (depends_on) and the revision's readiness: the JVM
      # boot, the Liquibase migrations and the first Cloud SQL connection.
      startup_probe {
        initial_delay_seconds = 10
        period_seconds        = 10
        timeout_seconds       = 5
        failure_threshold     = 30
        http_get {
          path = "/health"
          port = 20900
        }
      }

      liveness_probe {
        period_seconds    = 30
        timeout_seconds   = 5
        failure_threshold = 3
        http_get {
          path = "/health"
          port = 20900
        }
      }
    }

    volumes {
      name = "scratch"
      empty_dir {
        medium     = "DISK"
        size_limit = "${var.scratch_disk_gb}Gi"
      }
    }

    volumes {
      name = "edge-config"
      secret {
        secret = google_secret_manager_secret.s["haproxy-cfg"].secret_id
        items {
          version = google_secret_manager_secret_version.s["haproxy-cfg"].version
          path    = "haproxy.cfg"
        }
      }
    }
  }

  depends_on = [
    google_secret_manager_secret_iam_member.run,
    google_project_service.apis,
  ]
}
