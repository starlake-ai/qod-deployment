terraform {
  required_providers {
    google = {
      source = "hashicorp/google"
    }
    random = {
      source = "hashicorp/random"
    }
  }
}

# Instance names are unique per project and stay reserved for a week after
# deletion: a random suffix lets destroy + apply reuse the stack name.
resource "random_id" "suffix" {
  byte_length = 3
}

# Cloud SQL for PostgreSQL 16, private IP only (no public endpoint at all),
# TLS required, one zone (the single-node, no-HA posture).
resource "google_sql_database_instance" "pg" {
  name                = "${var.name}-pg-${random_id.suffix.hex}"
  database_version    = "POSTGRES_16"
  region              = var.region
  deletion_protection = var.deletion_protection

  settings {
    tier                        = var.tier
    edition                     = "ENTERPRISE"
    availability_type           = "ZONAL"
    disk_size                   = var.disk_size_gb
    disk_autoresize             = true
    deletion_protection_enabled = var.deletion_protection

    ip_configuration {
      ipv4_enabled    = false
      private_network = var.private_network
      ssl_mode        = "ENCRYPTED_ONLY"
    }

    backup_configuration {
      enabled = true
    }

    # Optional explicit connection ceiling (the fleet sets it: every node holds
    # its own catalog connections). null keeps Cloud SQL's memory-based default.
    dynamic "database_flags" {
      for_each = var.max_connections == null ? [] : [var.max_connections]
      content {
        name  = "max_connections"
        value = tostring(database_flags.value)
      }
    }
  }
}

# The control-plane database QoD expects (QOD_PG_DBNAME=qod). Tenant
# databases are created by QoD at runtime from the `postgres` database, which
# Cloud SQL ships by default.
# ABANDON on destroy: deleting the instance drops the database anyway, and a
# DELETE fails while QoD still holds connections to it.
resource "google_sql_database" "qod" {
  name            = "qod"
  instance        = google_sql_database_instance.pg.name
  deletion_policy = "ABANDON"
}

# Users created through the Cloud SQL API are members of cloudsqlsuperuser,
# which holds CREATEDB: QoD can create its tenant databases as this user.
resource "random_password" "qod" {
  length  = 32
  special = false
}

# ABANDON on destroy: QoD's tenant databases are owned by this role, so a
# DROP ROLE fails once one exists; deleting the instance removes the role.
resource "google_sql_user" "qod" {
  name            = "qod"
  instance        = google_sql_database_instance.pg.name
  password        = random_password.qod.result
  deletion_policy = "ABANDON"
}
