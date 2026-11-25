terraform {
  required_providers {
    openstack = {
      source = "terraform-provider-openstack/openstack"
    }
  }
}

# OVHcloud Public Cloud Load Balancer (Octavia): one L4 TCP load balancer in
# front of the manager VMs. OVH requires a flavor (small, medium, large, xl).
data "openstack_lb_flavor_v2" "lb" {
  name = var.flavor
}

locals {
  # Long-lived FlightSQL and DuckDB sessions: Octavia's default 50 s idle
  # timeout would cut idle client connections, so allow an hour.
  idle_timeout_ms = 3600000

  all_listeners = {
    # Closed while no client range is listed: an Octavia listener with empty
    # allowed_cidrs admits everyone, so no listener exists at all instead.
    flightsql = {
      enabled = length(var.flightsql_allowed_cidrs) > 0
      port    = 31338
      cidrs   = var.flightsql_allowed_cidrs
      members = var.manager_ips
      http_hc = true
      backup  = false
    }
    duckdb = {
      enabled = length(var.flightsql_allowed_cidrs) > 0
      port    = 9494
      cidrs   = var.flightsql_allowed_cidrs
      members = var.manager_ips
      http_hc = true
      backup  = false
    }
    rest = {
      enabled = var.rest_ui_public
      port    = 20900
      cidrs   = [var.operator_cidr]
      members = var.manager_ips
      http_hc = true
      backup  = false
    }
    # SSH bastion path: manager 0, the other managers as backup members that
    # take over only while manager 0 fails its check; the other VMs through
    # ssh -J. One active member keeps "ssh to the load balancer" meaning one
    # known host.
    ssh = {
      enabled = true
      port    = 22
      cidrs   = [var.operator_cidr]
      members = var.manager_ips
      http_hc = false
      backup  = true
    }
  }
  listeners = { for k, v in local.all_listeners : k => v if v.enabled }

  members = merge([
    for k, v in local.listeners : {
      for i, ip in v.members : "${k}-${i}" => {
        listener = k, address = ip, port = v.port, http_hc = v.http_hc
        backup   = v.backup && i > 0
      }
    }
  ]...)
}

resource "openstack_lb_loadbalancer_v2" "lb" {
  name           = "${var.name}-lb"
  vip_network_id = var.network_openstack_id
  vip_subnet_id  = var.subnet_id
  vip_address    = var.vip_address
  flavor_id      = data.openstack_lb_flavor_v2.lb.flavor_id
}

resource "openstack_lb_listener_v2" "l" {
  for_each               = local.listeners
  name                   = "${var.name}-${each.key}"
  loadbalancer_id        = openstack_lb_loadbalancer_v2.lb.id
  protocol               = "TCP"
  protocol_port          = each.value.port
  allowed_cidrs          = each.value.cidrs
  timeout_client_data    = local.idle_timeout_ms
  timeout_member_data    = local.idle_timeout_ms
  timeout_member_connect = 5000
}

resource "openstack_lb_pool_v2" "p" {
  for_each    = local.listeners
  name        = "${var.name}-${each.key}"
  listener_id = openstack_lb_listener_v2.l[each.key].id
  protocol    = "TCP"
  lb_method   = "LEAST_CONNECTIONS"
}

# Manager pools are health-checked on the REST port (GET /health answers 200
# on every replica, leader or not); the SSH pool on its own port.
resource "openstack_lb_monitor_v2" "m" {
  for_each       = local.listeners
  pool_id        = openstack_lb_pool_v2.p[each.key].id
  type           = each.value.http_hc ? "HTTP" : "TCP"
  http_method    = each.value.http_hc ? "GET" : null
  url_path       = each.value.http_hc ? "/health" : null
  expected_codes = each.value.http_hc ? "200" : null
  delay          = 5
  timeout        = 3
  max_retries    = 2
}

resource "openstack_lb_member_v2" "m" {
  for_each      = local.members
  pool_id       = openstack_lb_pool_v2.p[each.value.listener].id
  address       = each.value.address
  protocol_port = each.value.port
  subnet_id     = var.subnet_id
  monitor_port  = each.value.http_hc ? 20900 : null
  backup        = each.value.backup
}

# Public mode: a floating IP from Ext-Net on the load balancer's VIP port.
# Floating IPs need a router with an external gateway on the private network:
# the Public Cloud Gateway (network module) is that router.
resource "openstack_networking_floatingip_v2" "lb" {
  count = var.public ? 1 : 0
  pool  = "Ext-Net"
}

resource "openstack_networking_floatingip_associate_v2" "lb" {
  count       = var.public ? 1 : 0
  floating_ip = openstack_networking_floatingip_v2.lb[0].address
  port_id     = openstack_lb_loadbalancer_v2.lb.vip_port_id
}
