terraform {
  required_providers {
    google = {
      source = "hashicorp/google"
    }
  }
}

# A metadata change (user-data included) is applied to a running instance in
# place, and cloud-init does not run again on an instance that already booted.
# Hashing each VM's rendered script into this resource and replacing that VM
# when it changes keeps "changed user_data" meaning "fresh instance".
resource "terraform_data" "user_data" {
  count = length(var.ips)
  input = sha256(var.user_data[count.index])
}

# Fleet VMs: internal IP only (fixed, so cloud-init can name the managers
# before any VM exists), egress through Cloud NAT, no Google identity.
resource "google_compute_instance" "vm" {
  count        = length(var.ips)
  name         = "${var.name}-w${count.index}"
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

  network_interface {
    subnetwork = var.subnet_id
    network_ip = var.ips[count.index]
  }

  metadata = {
    user-data              = var.user_data[count.index]
    ssh-keys               = "ubuntu:${var.ssh_public_key}"
    block-project-ssh-keys = "TRUE"
    enable-oslogin         = "FALSE"
  }

  # No service_account block: the VMs carry no Google identity. Managers reach
  # the bucket with the dedicated HMAC key; workers get it in assignments.

  shielded_instance_config {
    enable_secure_boot          = true
    enable_vtpm                 = true
    enable_integrity_monitoring = true
  }

  lifecycle {
    replace_triggered_by = [terraform_data.user_data[count.index]]
  }
}
