terraform {
  required_providers {
    openstack = {
      source = "terraform-provider-openstack/openstack"
    }
  }
}

# Dedicated security group; the instance is attached ONLY to this group, not
# to "default", so the effective ingress policy is exactly what is below:
# implicit deny + these rules (SR-4). Egress stays open (package installs,
# GitHub release download, S3 endpoint).
resource "openstack_networking_secgroup_v2" "qod" {
  name                 = "${var.name}-edge"
  description          = "quack-on-demand single node: FlightSQL from allowed CIDRs, SSH from operator"
  delete_default_rules = true
}

resource "openstack_networking_secgroup_rule_v2" "egress_v4" {
  direction         = "egress"
  ethertype         = "IPv4"
  security_group_id = openstack_networking_secgroup_v2.qod.id
}

resource "openstack_networking_secgroup_rule_v2" "egress_v6" {
  direction         = "egress"
  ethertype         = "IPv6"
  security_group_id = openstack_networking_secgroup_v2.qod.id
}

# FlightSQL edge: one rule per caller-supplied CIDR. Default list is empty,
# so a fresh apply exposes NOTHING until the operator opts in (SR-4).
resource "openstack_networking_secgroup_rule_v2" "flightsql" {
  for_each          = toset(var.flightsql_allowed_cidrs)
  direction         = "ingress"
  ethertype         = "IPv4"
  protocol          = "tcp"
  port_range_min    = 31338
  port_range_max    = 31338
  remote_ip_prefix  = each.value
  security_group_id = openstack_networking_secgroup_v2.qod.id
}

resource "openstack_networking_secgroup_rule_v2" "ssh" {
  direction         = "ingress"
  ethertype         = "IPv4"
  protocol          = "tcp"
  port_range_min    = 22
  port_range_max    = 22
  remote_ip_prefix  = var.operator_cidr
  security_group_id = openstack_networking_secgroup_v2.qod.id
}

# REST/UI is closed by default (SR-3): the service itself binds 0.0.0.0, so
# the packet filter is what keeps the management plane private. Reach it via
# `ssh -L 20900:localhost:20900` unless rest_ui_public is set.
resource "openstack_networking_secgroup_rule_v2" "rest_ui" {
  count             = var.rest_ui_public ? 1 : 0
  direction         = "ingress"
  ethertype         = "IPv4"
  protocol          = "tcp"
  port_range_min    = 20900
  port_range_max    = 20900
  remote_ip_prefix  = var.operator_cidr
  security_group_id = openstack_networking_secgroup_v2.qod.id
}
