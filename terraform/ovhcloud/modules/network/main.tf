terraform {
  required_providers {
    ovh = {
      source  = "ovh/ovh"
      version = "~> 2.0"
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
  vlan_id      = var.vlan_id
}

# DHCP on: the instance's private NIC and the DB nodes get addresses without
# per-host config. Public mode: no gateway IP, this subnet never routes to the
# internet and the VM's public NIC is its only egress (FR-2). Private mode:
# the subnet gets a gateway IP that the Public Cloud Gateway below takes, so
# DHCP hands the VM a default route through it (SNAT egress, no inbound).
# network_id is the regional OpenStack UUID: the API refuses the pn-<n>_<vlan>
# id of the private network ("invalid uuid"). Subnets created before this
# hold the pn- id in their state, and the attribute forces replacement:
# ignore_changes keeps them (a create always uses the UUID). Their refresh
# fails on the pn- id: see the README's migration steps.
resource "ovh_cloud_project_network_private_subnet_v2" "subnet" {
  service_name      = var.service_name
  network_id        = ovh_cloud_project_network_private.net.regions_openstack_ids[var.region]
  region            = var.region
  name              = "${var.name}-subnet"
  cidr              = var.cidr
  dhcp              = true
  enable_gateway_ip = var.enable_gateway

  # Optional: keep DHCP-assigned addresses (gateway, database nodes, load
  # balancer ports) out of a low range reserved for fixed VM addresses.
  dynamic "allocation_pools" {
    for_each = var.dhcp_pool_start != "" ? [1] : []
    content {
      start = var.dhcp_pool_start
      end   = var.dhcp_pool_end
    }
  }

  lifecycle {
    ignore_changes = [network_id]
  }
}

# Egress for a VM with no public IP: image pulls, package installs, S3.
resource "ovh_cloud_project_gateway" "gw" {
  count        = var.enable_gateway ? 1 : 0
  service_name = var.service_name
  name         = "${var.name}-gateway"
  model        = var.gateway_model
  region       = var.region
  network_id   = ovh_cloud_project_network_private.net.regions_openstack_ids[var.region]
  subnet_id    = ovh_cloud_project_network_private_subnet_v2.subnet.id
}
