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

# Random suffix: bucket names are global across all of GCS. Kept even when
# bucket_name is set, so switching between the two never churns the state.
resource "random_id" "bucket" {
  byte_length = 4
}

locals {
  bucket_name = var.bucket_name != "" ? var.bucket_name : "${var.name}-ducklake-${random_id.bucket.hex}"
}

# Not force_destroy: a bucket holding DuckLake data must be emptied on purpose
# before terraform destroy can remove it.
resource "google_storage_bucket" "ducklake" {
  name                        = local.bucket_name
  location                    = var.region
  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = false
}

# Dedicated identity for QoD, scoped to this one bucket (SR-5). The VM itself
# carries no service account: QoD reaches GCS with this identity's HMAC key
# through the S3-compatible XML API.
resource "google_service_account" "ducklake" {
  account_id   = "${var.name}-ducklake"
  display_name = "${var.name} DuckLake bucket access (terraform-managed)"
}

resource "google_storage_bucket_iam_member" "ducklake" {
  bucket = google_storage_bucket.ducklake.name
  role   = "roles/storage.objectAdmin"
  member = "serviceAccount:${google_service_account.ducklake.email}"
}

resource "google_storage_hmac_key" "ducklake" {
  service_account_email = google_service_account.ducklake.email
}
