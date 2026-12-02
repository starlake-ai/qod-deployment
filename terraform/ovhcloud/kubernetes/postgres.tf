# Private only: the database joins the cluster's subnet and has no public
# endpoint. It accepts that subnet, where the nodes' private addresses (and
# the pods masqueraded behind them) live.
module "postgres" {
  source = "../modules/postgres"

  service_name         = var.service_name
  region               = local.db_region
  name                 = var.name
  plan                 = var.db_plan
  flavor               = var.db_flavor
  pg_version           = var.db_version
  deletion_protection  = var.db_deletion_protection
  port_override        = 0
  network_openstack_id = module.network.network_openstack_id
  subnet_id            = module.network.subnet_id
  ip_restrictions      = [var.network_cidr]
}

# QoD's maintenance database: the managers connect to "postgres" (PG_ADMIN_DB)
# to CREATE DATABASE, and a query pod's spawn script probes it the same way.
# OVH clusters ship only defaultdb.
resource "ovh_cloud_project_database_database" "postgres" {
  service_name = var.service_name
  engine       = "postgresql"
  cluster_id   = module.postgres.cluster_id
  name         = "postgres"

  # After the module's qod database and avnadmin user: the OVH API refuses
  # (409) a change to a cluster while another one is in progress.
  depends_on = [module.postgres]
}

locals {
  # Managed databases live in datacenters (GET .../database/availability lists
  # GRA, SBG, DE...), not in OpenStack regions (GRA9): the provider's private
  # network examples pass the datacenter with the regional network. Unlisted
  # regions pass through; db_region overrides.
  db_regions = {
    GRA9  = "GRA", SBG5 = "SBG", DE1 = "DE", UK1 = "UK", WAW1 = "WAW", BHS5 = "BHS",
    RBX-A = "RBX", AP-SOUTH-MUM-1 = "AP-SOUTH-MUM",
  }
  db_region = var.db_region != "" ? var.db_region : lookup(local.db_regions, var.region, var.region)

  postgres = {
    host     = module.postgres.host
    port     = module.postgres.port
    user     = module.postgres.username # avnadmin: CREATEDB, not superuser
    database = "qod"                    # created by the module
    cidr     = var.network_cidr         # narrows the pods' PostgreSQL egress
  }
}
