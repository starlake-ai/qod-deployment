terraform {
  required_providers {
    ovh = {
      source = "ovh/ovh"
    }
  }
}

# Private network carrying VM <-> managed PostgreSQL traffic (FR-2).
# vlan_id is fixed (not 0) so a port-conflict with another stack in the same
# project fails loudly at apply instead of silently sharing a segment.
resource "ovh_cloud_project_network_private" "net" {
  service_name = var.service_name
  name         = "${var.name}-private"
  regions      = [var.region]
  vlan_id      = 142
}

# DHCP on: the instance's private NIC and the DB nodes get addresses without
# per-host config. No gateway IP: this subnet must never route to the
# internet; the VM's public NIC is its only egress (FR-2).
resource "ovh_cloud_project_network_private_subnet_v2" "subnet" {
  service_name      = var.service_name
  network_id        = ovh_cloud_project_network_private.net.id
  region            = var.region
  name              = "${var.name}-subnet"
  cidr              = var.cidr
  dhcp              = true
  enable_gateway_ip = false
}
