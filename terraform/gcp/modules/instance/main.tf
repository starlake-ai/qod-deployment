terraform {
  required_providers {
    google = {
      source = "hashicorp/google"
    }
  }
}

# Static external address, public mode only; private mode has no external IP
# and egresses through Cloud NAT.
resource "google_compute_address" "public" {
  count  = var.public ? 1 : 0
  name   = "${var.name}-manager"
  region = var.region
}

# A metadata change (user-data included) is applied to a running instance in
# place, and cloud-init does not run again on an instance that already booted.
# Hashing the rendered script into this resource and replacing the instance
# when it changes keeps "changed user_data" meaning "fresh instance", as on
# the other clouds. The data disk is a separate resource and is reattached.
resource "terraform_data" "user_data" {
  input = sha256(var.user_data)
}

resource "google_compute_instance" "qod" {
  name         = "${var.name}-manager"
  zone         = var.zone
  machine_type = var.machine_type
  tags         = [var.target_tag]

  boot_disk {
    initialize_params {
      image = var.image
      size  = 30
      type  = "pd-balanced"
    }
  }

  # Optional local NVMe SSDs: DuckDB spill only (cloud-init RAID0s them).
  dynamic "scratch_disk" {
    for_each = range(var.local_ssd_count)
    content {
      interface = "NVME"
    }
  }

  # Shows up as /dev/disk/by-id/google-qod-data, which cloud-init waits for.
  dynamic "attached_disk" {
    for_each = var.attach_data_volume ? [var.data_disk_self_link] : []
    content {
      source      = attached_disk.value
      device_name = "qod-data"
    }
  }

  network_interface {
    subnetwork = var.subnet_id

    dynamic "access_config" {
      for_each = var.public ? [google_compute_address.public[0].address] : []
      content {
        nat_ip = access_config.value
      }
    }
  }

  metadata = {
    user-data              = var.user_data
    ssh-keys               = "ubuntu:${var.ssh_public_key}"
    block-project-ssh-keys = "TRUE"
    enable-oslogin         = "FALSE"
  }

  # No service_account block: the VM carries no Google identity. QoD reaches
  # its bucket with the dedicated HMAC key in the env file instead.

  shielded_instance_config {
    enable_secure_boot          = true
    enable_vtpm                 = true
    enable_integrity_monitoring = true
  }

  lifecycle {
    replace_triggered_by = [terraform_data.user_data]
  }
}
