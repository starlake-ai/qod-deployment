terraform {
  required_providers {
    openstack = {
      source = "terraform-provider-openstack/openstack"
    }
  }
}

# Persistent data volume for the local modes (ducklake_storage = "local",
# postgres_mode = "local"). A separate resource from the instance, so an
# instance replacement (new cloud-init, new flavor) reattaches the same data.
# cloud-init formats it only when it carries no filesystem yet.
resource "openstack_blockstorage_volume_v3" "data" {
  name        = "${var.name}-data"
  description = "quack-on-demand local data (DuckLake parquet and/or PostgreSQL)"
  size        = var.size_gb
  volume_type = var.volume_type
}
