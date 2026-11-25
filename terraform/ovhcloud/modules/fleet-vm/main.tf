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

# One VM per fleet server. Private network only, with the fixed address the
# rendered cloud-init expects (advertise host, internal URL, HAProxy
# backends); egress through the Public Cloud Gateway. user_data rides a config
# drive so cloud-init does not depend on the metadata service on the private
# network.
resource "openstack_compute_instance_v2" "vm" {
  count           = length(var.ips)
  name            = "${var.name}-w${count.index}"
  image_id        = data.openstack_images_image_v2.os.id
  flavor_id       = data.openstack_compute_flavor_v2.flavor.id
  key_pair        = openstack_compute_keypair_v2.ssh.name
  security_groups = [var.secgroup_name]
  user_data       = var.user_data[count.index]
  config_drive    = true

  network {
    uuid        = var.network_openstack_id
    fixed_ip_v4 = var.ips[count.index]
  }

  # A fleet is upgraded one VM at a time (see the README), so an apply never
  # replaces VMs on its own: a changed script (qod_version, manager_count,
  # TLS material) or a newer Ubuntu image reaches a VM only when that VM is
  # replaced on purpose, with terraform apply -replace.
  lifecycle {
    ignore_changes = [image_id, user_data]
  }
}
