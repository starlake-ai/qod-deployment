terraform {
  required_providers {
    google = {
      source = "hashicorp/google"
    }
  }
}

# Persistent data disk for the local modes (ducklake_storage = "local",
# postgres_mode = "local"). A separate resource from the instance, so an
# instance replacement reattaches the same data. cloud-init formats it only
# when it carries no filesystem yet.
resource "google_compute_disk" "data" {
  name = "${var.name}-data"
  zone = var.zone
  size = var.size_gb
  type = var.type
}
