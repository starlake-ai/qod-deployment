terraform {
  required_providers {
    openstack = {
      source = "terraform-provider-openstack/openstack"
    }
  }
}

resource "openstack_compute_keypair_v2" "ssh" {
  name       = "${var.name}-key"
  public_key = var.ssh_public_key
}

data "openstack_images_image_v2" "os" {
  name        = var.image_name
  most_recent = true
}

data "openstack_compute_flavor_v2" "flavor" {
  name = var.flavor
}

# Public mode, two NICs: Ext-Net (public; SSH + FlightSQL, filtered by the
# secgroup) and the private network (PostgreSQL). OVH's Ext-Net hands the
# instance a directly-routed public IP: no floating IP or router exists for
# it, so a stable address across rebuilds is not available on this path; DNS
# or the terraform output is the stable handle.
#
# Private mode, one NIC: the private network only; its default route goes
# through the Public Cloud Gateway (network module). user_data rides a config
# drive so cloud-init does not depend on the metadata service being reachable
# from the private network.
resource "openstack_compute_instance_v2" "qod" {
  name            = "${var.name}-manager"
  image_id        = data.openstack_images_image_v2.os.id
  flavor_id       = data.openstack_compute_flavor_v2.flavor.id
  key_pair        = openstack_compute_keypair_v2.ssh.name
  security_groups = [var.secgroup_name]
  user_data       = var.user_data
  config_drive    = var.public ? null : true

  dynamic "network" {
    for_each = var.public ? ["Ext-Net"] : []
    content {
      name = network.value
    }
  }

  network {
    uuid = var.network_openstack_id
  }

  # A newer Ubuntu image alone does not replace the instance; a changed script
  # does, and the replacement boots the newest image.
  lifecycle {
    ignore_changes = [image_id]
  }
}

# Attached after boot: cloud-init waits for the disk to appear.
resource "openstack_compute_volume_attach_v2" "data" {
  count       = var.attach_data_volume ? 1 : 0
  instance_id = openstack_compute_instance_v2.qod.id
  volume_id   = var.data_volume_id
}

locals {
  # First IPv4 on the Ext-Net NIC (null in private mode).
  public_ip  = try([for a in openstack_compute_instance_v2.qod.network : a.fixed_ip_v4 if a.name == "Ext-Net"][0], null)
  private_ip = try([for a in openstack_compute_instance_v2.qod.network : a.fixed_ip_v4 if a.uuid == var.network_openstack_id][0], null)
}
