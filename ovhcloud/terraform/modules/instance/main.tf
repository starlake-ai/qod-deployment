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

# Two NICs: Ext-Net (public; SSH + FlightSQL, filtered by the secgroup) and
# the private network (PostgreSQL). OVH's Ext-Net hands the instance a
# directly-routed public IP: no floating IP or router exists for it, so a
# stable address across rebuilds is not available on this path; DNS or the
# terraform output is the stable handle (documented in docs/operations.md).
resource "openstack_compute_instance_v2" "qod" {
  name            = "${var.name}-manager"
  image_id        = data.openstack_images_image_v2.os.id
  flavor_id       = data.openstack_compute_flavor_v2.flavor.id
  key_pair        = openstack_compute_keypair_v2.ssh.name
  security_groups = [var.secgroup_name]
  user_data       = var.user_data

  network {
    name = "Ext-Net"
  }

  network {
    uuid = var.network_openstack_id
  }
}

locals {
  # First IPv4 on the Ext-Net NIC.
  public_ip = [for a in openstack_compute_instance_v2.qod.network : a.fixed_ip_v4 if a.name == "Ext-Net"][0]
}
