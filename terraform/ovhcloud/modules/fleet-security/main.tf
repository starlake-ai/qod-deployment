terraform {
  required_providers {
    openstack = {
      source = "terraform-provider-openstack/openstack"
    }
  }
}

# Fleet VMs have no public IP: every packet reaching them comes from the
# private subnet, either another fleet VM or the load balancer's amphora,
# which does not preserve client addresses. Client filtering therefore happens
# on the load balancer listeners (allowed_cidrs); this group only admits the
# subnet, on the ports the fleet uses. Egress stays open (image pulls,
# packages, S3, managed PostgreSQL), through the Public Cloud Gateway.
resource "openstack_networking_secgroup_v2" "fleet" {
  name                 = "${var.name}-fleet"
  description          = "quack-on-demand fleet: fleet ports from the private subnet only"
  delete_default_rules = true
}

resource "openstack_networking_secgroup_rule_v2" "egress_v4" {
  direction         = "egress"
  ethertype         = "IPv4"
  security_group_id = openstack_networking_secgroup_v2.fleet.id
}

resource "openstack_networking_secgroup_rule_v2" "egress_v6" {
  direction         = "egress"
  ethertype         = "IPv6"
  security_group_id = openstack_networking_secgroup_v2.fleet.id
}

# 22 SSH (through the load balancer), 9494 DuckDB front door, 20900 REST and
# heartbeats, 20901 node verdict callbacks, 21900 fleet node, 21901 the nodes'
# exchange port (distributed queries), 31338 FlightSQL.
resource "openstack_networking_secgroup_rule_v2" "subnet" {
  for_each          = toset(["22", "9494", "20900", "20901", "21900", "21901", "31338"])
  direction         = "ingress"
  ethertype         = "IPv4"
  protocol          = "tcp"
  port_range_min    = tonumber(each.value)
  port_range_max    = tonumber(each.value)
  remote_ip_prefix  = var.subnet_cidr
  security_group_id = openstack_networking_secgroup_v2.fleet.id
}
