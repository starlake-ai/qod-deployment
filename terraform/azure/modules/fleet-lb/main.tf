terraform {
  required_providers {
    azurerm = {
      source = "hashicorp/azurerm"
    }
  }
}

locals {
  frontend = "clients"
  # Client ports always balanced across the managers; REST/UI only on request.
  rule_ports = merge(
    { flightsql = 31338, duckdb = 9494 },
    var.rest_ui_public ? { rest = 20900 } : {},
  )
}

# Public mode only: the clients' address. The VMs themselves have no public
# IP; the load balancer does not give them egress either (outbound SNAT is
# off on every rule), the NAT gateway does.
resource "azurerm_public_ip" "lb" {
  count               = var.public ? 1 : 0
  name                = "${var.name}-lb-ip"
  location            = var.location
  resource_group_name = var.resource_group_name
  allocation_method   = "Static"
  sku                 = "Standard"
}

# Standard SKU: a layer 4 pass-through load balancer. It keeps the client's
# source IP, so the VM subnet's NSG filters clients (flightsql_allowed_cidrs,
# operator_cidr); its health probes come from the AzureLoadBalancer service
# tag, which Azure's default NSG rules allow.
resource "azurerm_lb" "this" {
  name                = "${var.name}-lb"
  location            = var.location
  resource_group_name = var.resource_group_name
  sku                 = "Standard"

  frontend_ip_configuration {
    name                          = local.frontend
    public_ip_address_id          = var.public ? azurerm_public_ip.lb[0].id : null
    subnet_id                     = var.public ? null : var.subnet_id
    private_ip_address_allocation = var.public ? null : "Static"
    private_ip_address            = var.public ? null : var.private_frontend_ip
  }
}

resource "azurerm_lb_backend_address_pool" "managers" {
  name            = "managers"
  loadbalancer_id = azurerm_lb.this.id
}

resource "azurerm_network_interface_backend_address_pool_association" "managers" {
  count                   = var.manager_count
  network_interface_id    = var.manager_nic_ids[count.index]
  ip_configuration_name   = var.ip_configuration_name
  backend_address_pool_id = azurerm_lb_backend_address_pool.managers.id
}

# Every manager replica answers /health on the REST port; a stopped or
# unhealthy one leaves the rotation after two failed probes.
resource "azurerm_lb_probe" "health" {
  name                = "manager-health"
  loadbalancer_id     = azurerm_lb.this.id
  protocol            = "Http"
  port                = 20900
  request_path        = "/health"
  interval_in_seconds = 5
  number_of_probes    = 2
}

resource "azurerm_lb_rule" "clients" {
  for_each                       = local.rule_ports
  name                           = each.key
  loadbalancer_id                = azurerm_lb.this.id
  protocol                       = "Tcp"
  frontend_port                  = each.value
  backend_port                   = each.value
  frontend_ip_configuration_name = local.frontend
  backend_address_pool_ids       = [azurerm_lb_backend_address_pool.managers.id]
  probe_id                       = azurerm_lb_probe.health.id
  disable_outbound_snat          = true
  tcp_reset_enabled              = true
  # FlightSQL sessions are long-lived gRPC streams: allow 30 idle minutes.
  idle_timeout_in_minutes = 30
}

# SSH entry point: frontend port 22 goes to manager 0 only. Reach the other
# VMs from there (ssh -J). The NSG limits port 22 to operator_cidr.
resource "azurerm_lb_nat_rule" "ssh" {
  name                           = "ssh-manager0"
  resource_group_name            = var.resource_group_name
  loadbalancer_id                = azurerm_lb.this.id
  protocol                       = "Tcp"
  frontend_port                  = 22
  backend_port                   = 22
  frontend_ip_configuration_name = local.frontend
  idle_timeout_in_minutes        = 30
}

resource "azurerm_network_interface_nat_rule_association" "ssh" {
  network_interface_id  = var.manager_nic_ids[0]
  ip_configuration_name = var.ip_configuration_name
  nat_rule_id           = azurerm_lb_nat_rule.ssh.id
}
