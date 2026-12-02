# --- Catalog: Cloud SQL for PostgreSQL 16, private IP only, TLS required -------
module "postgres" {
  source = "../modules/postgres"

  name                = local.name
  region              = var.region
  tier                = var.db_tier
  disk_size_gb        = var.db_disk_size_gb
  deletion_protection = var.deletion_protection
  max_connections     = var.db_max_connections
  private_network     = module.network.sql_private_network

  depends_on = [google_project_service.apis]
}

# --- Data: a regional bucket, read and written through GCS's S3-compatible
# XML API with an HMAC key of a bucket-scoped service account ------------------
module "storage" {
  source = "../modules/storage"

  name        = local.name
  region      = var.region
  bucket_name = var.bucket_name

  depends_on = [google_project_service.apis]
}

# --- high_performance: an Anywhere Cache (now "Rapid Cache") in the query zone.
# Destroying the cache only disables it; Google documents a 1-hour grace
# period for a disabled cache, and a bucket cannot be deleted while it has a
# cache. Measured in europe-west1-b: one disabled cache was gone after 62 to
# 65 minutes, another after 65.5, which made a delete at 65 minutes fail. The
# sleep sits between them, with margin: on destroy the cache goes, the sleep
# waits, the bucket goes.
resource "time_sleep" "anywhere_cache_grace" {
  count            = local.high_performance ? 1 : 0
  destroy_duration = "4500s"

  depends_on = [module.storage]
}

resource "google_storage_anywhere_cache" "query" {
  count = local.high_performance ? 1 : 0

  bucket = module.storage.bucket
  zone   = local.zone
  ttl    = var.anywhere_cache_ttl

  # Google may wait up to 48 hours for capacity in the zone (see the README).
  timeouts {
    create = var.anywhere_cache_create_timeout
  }

  depends_on = [time_sleep.anywhere_cache_grace]
}

locals {
  # s3://, not gs://: chart 0.16.1 wires the HMAC key only for s3://, s3a://
  # and r2:// paths. GCS signs SigV4 with any region ("auto", as the other GCP
  # stacks); path style avoids TLS name mismatches on dotted bucket names.
  data_path = "s3://${module.storage.bucket}/qod/"
  s3 = {
    endpoint  = "storage.googleapis.com"
    region    = "auto"
    url_style = "path"
    use_ssl   = true
  }

  postgres = {
    host     = module.postgres.host
    port     = module.postgres.port
    user     = module.postgres.username
    database = "qod"
    # The managers' and query pods' egress on 5432 goes to the instance only.
    cidr = "${module.postgres.host}/32"
  }
}
