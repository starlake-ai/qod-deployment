locals {
  name          = var.name_prefix
  azure_monitor = var.telemetry_destination == "azure_monitor"

  node_subnet_cidr = cidrsubnet(var.vnet_cidr, 8, 1)
  pg_subnet_cidr   = cidrsubnet(var.vnet_cidr, 8, 2)

  # The AKS defaults, written out so the README and the VNet check can rely
  # on them.
  pod_cidr       = "10.244.0.0/16"
  service_cidr   = "10.0.0.0/16"
  dns_service_ip = "10.0.0.10"

  api_server_cidrs = distinct(concat([var.operator_cidr], var.api_server_extra_cidrs))

  # The query pool's label and taint. Query pods land there only through a
  # pool cohort placement (see the query_pool_placement output).
  query_label = { "qod.starlake.ai/pool" = "query" }
  query_taint = { key = "qod.starlake.ai/query", value = "true", effect = "NoSchedule" }
  query_placement = {
    nodeSelector = local.query_label
    tolerations  = [{ key = local.query_taint.key, operator = "Equal", value = local.query_taint.value, effect = local.query_taint.effect }]
  }
}

# One resource group holds the whole stack, so teardown is one place. AKS
# adds its own node resource group (MC_<rg>_<cluster>_<region>) and the Azure
# Monitor workspace a managed one (MA_...); both go with their owner.
resource "azurerm_resource_group" "this" {
  name     = "${local.name}-rg"
  location = var.location
}

# The stack's own VNet. terraform/azure/modules/network does not fit: its NSG
# denies VNet inbound traffic, which would cut node-to-node traffic.
resource "azurerm_virtual_network" "this" {
  name                = "${local.name}-vnet"
  location            = var.location
  resource_group_name = azurerm_resource_group.this.name
  address_space       = [var.vnet_cidr]
}

# AKS nodes. No NSG here: AKS manages the node NSG in its node resource
# group (load balancer rules from loadBalancerSourceRanges land there).
# Egress goes through the cluster's Standard Load Balancer outbound rule,
# never through Azure's implicit default outbound access.
resource "azurerm_subnet" "nodes" {
  name                            = "${local.name}-nodes"
  resource_group_name             = azurerm_resource_group.this.name
  virtual_network_name            = azurerm_virtual_network.this.name
  address_prefixes                = [local.node_subnet_cidr]
  default_outbound_access_enabled = false
}

# Flexible Server with private access needs a subnet delegated to it,
# holding nothing else. Its CIDR also narrows the QoD pods' PostgreSQL egress
# (postgres.cidr).
resource "azurerm_subnet" "postgres" {
  name                            = "${local.name}-pg"
  resource_group_name             = azurerm_resource_group.this.name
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
