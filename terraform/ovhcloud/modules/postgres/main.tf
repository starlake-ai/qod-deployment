terraform {
  required_providers {
    ovh = {
      source  = "ovh/ovh"
      version = "~> 2.0"
    }
  }
}

# Managed PostgreSQL on the PRIVATE network only (FR-2): a cluster created
# with nodes{network_id,subnet_id} gets no public endpoint at all, which is
# what AC-6 verifies from outside. essential plan = 1 node, matching the
# spec's explicit no-HA posture.
resource "ovh_cloud_project_database" "pg" {
  service_name = var.service_name
  description  = "${var.name}-catalog"
  engine       = "postgresql"
  version      = var.pg_version
  plan         = var.plan
  flavor       = var.flavor

  deletion_protection = var.deletion_protection

  nodes {
    region     = var.region
    network_id = var.network_openstack_id
    subnet_id  = var.subnet_id
  }

  # Who may connect. OVH's vRack guide authorises the whole private network:
  # the MKS stack passes its nodes' subnet. Empty: the cluster's list is left
  # as it is (the fleet and single-node stacks).
  dynamic "ip_restrictions" {
    for_each = var.ip_restrictions
    content {
      ip          = ip_restrictions.value
      description = "${var.name} private subnet"
    }
  }

  # DuckLake catalog access relies on session-scoped Postgres state
  # (prepared statements, advisory locks). We deliberately create NO
  # ovh_cloud_project_database_postgresql_connection_pool: clients connect
  # straight to the cluster endpoint. If you add a pool later it MUST be
  # mode = "session".

  timeouts {
    create = "40m"
    update = "40m"
  }
}

# QoD connects as the cluster's built-in admin, avnadmin. It must hold
# CREATEDB: QoD creates one database per tenant-db at runtime. Users created
# through the OVH API get no CREATEDB and the API cannot grant it (privileges
# are SQL-only), while avnadmin has CREATEDB and CREATEROLE. A
# postgresql_user resource named "avnadmin" is mapped onto the existing admin
# by the provider: it creates nothing, and resets the password (read from the
# resource attribute, never set in code, SR-6) only when password_reset
# changes. Without password_reset the password attribute stays empty and QoD
# gets an empty password. A create always resets (password_reset is new).
# ignore_changes keeps later edits of the value from resetting a live
# password behind the VMs' back. A state written before password_reset holds
# an EMPTY password: recover it with
#   terraform apply -replace=<this resource's address>
# (the provider's delete of avnadmin only forgets it; the create adopts the
# admin again and resets). See "Upgrading an existing state" in
# terraform/ovhcloud/README.md.
resource "ovh_cloud_project_database_postgresql_user" "admin" {
  service_name   = var.service_name
  cluster_id     = ovh_cloud_project_database.pg.id
  name           = "avnadmin"
  password_reset = "initial"

  lifecycle {
    ignore_changes = [password_reset]
  }
}

# The control-plane database QoD expects (QOD_PG_DBNAME=qod). Tenant
# databases (`<tenant>_<suffix>`) are created by QoD itself at runtime, from
# the `postgres` maintenance database: OVH clusters ship only `defaultdb`, so
# the VM creates `postgres` when it is missing (qod-ensure-admin-db in the
# cloud-init template; a Terraform resource would fail on clusters that
# already have it).
resource "ovh_cloud_project_database_database" "qod" {
  service_name = var.service_name
  engine       = "postgresql"
  cluster_id   = ovh_cloud_project_database.pg.id
  name         = "qod"
}

locals {
  pg_endpoint = [for e in ovh_cloud_project_database.pg.endpoints : e if e.component == "postgresql"][0]
}
