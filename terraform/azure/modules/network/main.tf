terraform {
  required_providers {
    azurerm = {
      source = "hashicorp/azurerm"
    }
  }
}

locals {
  vm_subnet_cidr = cidrsubnet(var.vnet_cidr, 8, 1)
  pg_subnet_cidr = cidrsubnet(var.vnet_cidr, 8, 2)
}

resource "azurerm_virtual_network" "this" {
  name                = "${var.name}-vnet"
  location            = var.location
  resource_group_name = var.resource_group_name
  address_space       = [var.vnet_cidr]
}

# The VM's subnet. Default outbound access is off: egress is the VM's public
# IP (public mode) or the NAT gateway below (private mode), never Azure's
# implicit, unannounced default outbound.
resource "azurerm_subnet" "vm" {
  name                            = "${var.name}-vm"
  resource_group_name             = var.resource_group_name
  virtual_network_name            = azurerm_virtual_network.this.name
  address_prefixes                = [local.vm_subnet_cidr]
  default_outbound_access_enabled = false
}

# Managed PostgreSQL (Flexible Server) with private access needs a subnet
# delegated to it, holding nothing else. Only created when postgres_mode =
# "managed".
resource "azurerm_subnet" "postgres" {
  count                           = var.enable_postgres_subnet ? 1 : 0
  name                            = "${var.name}-pg"
  resource_group_name             = var.resource_group_name
  virtual_network_name            = azurerm_virtual_network.this.name
  address_prefixes                = [local.pg_subnet_cidr]
  default_outbound_access_enabled = false

  delegation {
    name = "postgres-flexible"
    service_delegation {
      name    = "Microsoft.DBforPostgreSQL/flexibleServers"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }
}

# --- Packet filter (SR-4) ----------------------------------------------------
# Applied to the VM subnet. The rules below are the only inbound openings.
# Azure's built-in AllowVnetInBound (65000) would also admit anything tagged
# VirtualNetwork, which covers peered VNets and VPN or ExpressRoute ranges as
# well as this VNet: deny-vnet-inbound overrides it, so a host reaching the
# private network gets no more than the allow-lists give it. The load
# balancer's health probes (AllowAzureLoadBalancerInBound) are not affected.
resource "azurerm_network_security_group" "vm" {
  name                = "${var.name}-vm-nsg"
  location            = var.location
  resource_group_name = var.resource_group_name
}

resource "azurerm_network_security_rule" "ssh" {
  name                        = "ssh-operator"
  priority                    = 100
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "22"
  source_address_prefix       = var.operator_cidr
  destination_address_prefix  = "*"
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.vm.name
}

# FlightSQL edge: one rule per caller-supplied CIDR. Default list is empty,
# so a fresh apply exposes NOTHING until the operator opts in.
resource "azurerm_network_security_rule" "flightsql" {
  count                       = length(var.flightsql_allowed_cidrs)
  name                        = "flightsql-${count.index}"
  priority                    = 200 + count.index
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "31338"
  source_address_prefix       = var.flightsql_allowed_cidrs[count.index]
  destination_address_prefix  = "*"
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.vm.name
}

# DuckDB `quack:` front door (9494), fleet stacks only: same sources as
# FlightSQL. Off by default, so the single-node NSG is unchanged.
resource "azurerm_network_security_rule" "duckdb" {
  count                       = var.open_duckdb_port ? length(var.flightsql_allowed_cidrs) : 0
  name                        = "duckdb-${count.index}"
  priority                    = 300 + count.index
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "9494"
  source_address_prefix       = var.flightsql_allowed_cidrs[count.index]
  destination_address_prefix  = "*"
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.vm.name
}

# REST/UI is closed by default (SR-3): the service binds 0.0.0.0, so this
# filter is what keeps the management plane private. Reach it through
# `ssh -L 20900:localhost:20900` unless rest_ui_public is set.
resource "azurerm_network_security_rule" "rest_ui" {
  count                       = var.rest_ui_public ? 1 : 0
  name                        = "rest-ui-operator"
  priority                    = 110
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "20900"
  source_address_prefix       = var.operator_cidr
  destination_address_prefix  = "*"
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.vm.name
}

# Between the VMs of the subnet (fleet stacks): heartbeats, node callbacks,
# the node port, the client ports and the SSH jump from manager 0.
resource "azurerm_network_security_rule" "vm_subnet" {
  count                       = length(var.vm_subnet_ports) > 0 ? 1 : 0
  name                        = "vm-subnet-internal"
  priority                    = 3000
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_ranges     = var.vm_subnet_ports
  source_address_prefix       = local.vm_subnet_cidr
  destination_address_prefix  = local.vm_subnet_cidr
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.vm.name
}

resource "azurerm_network_security_rule" "deny_vnet" {
  name                        = "deny-vnet-inbound"
  priority                    = 4000
  direction                   = "Inbound"
  access                      = "Deny"
  protocol                    = "*"
  source_port_range           = "*"
  destination_port_range      = "*"
  source_address_prefix       = "VirtualNetwork"
  destination_address_prefix  = "*"
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.vm.name
}

resource "azurerm_subnet_network_security_group_association" "vm" {
  subnet_id                 = azurerm_subnet.vm.id
  network_security_group_id = azurerm_network_security_group.vm.id
}

# --- Egress for a VM with no public IP (network_mode = "private") -------------
resource "azurerm_public_ip" "nat" {
  count               = var.enable_nat ? 1 : 0
  name                = "${var.name}-nat-ip"
  location            = var.location
  resource_group_name = var.resource_group_name
  allocation_method   = "Static"
  sku                 = "Standard"
}

resource "azurerm_nat_gateway" "this" {
  count               = var.enable_nat ? 1 : 0
  name                = "${var.name}-nat"
  location            = var.location
  resource_group_name = var.resource_group_name
  sku_name            = "Standard"
}

resource "azurerm_nat_gateway_public_ip_association" "this" {
  count                = var.enable_nat ? 1 : 0
  nat_gateway_id       = azurerm_nat_gateway.this[0].id
  public_ip_address_id = azurerm_public_ip.nat[0].id
}

resource "azurerm_subnet_nat_gateway_association" "vm" {
  count          = var.enable_nat ? 1 : 0
  subnet_id      = azurerm_subnet.vm.id
  nat_gateway_id = azurerm_nat_gateway.this[0].id
}
