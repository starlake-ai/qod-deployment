locals {
  name   = var.name_prefix
  public = var.network_mode == "public"

  # Deterministic private addresses: VM i is .(10 + i) of the VM subnet, VMs
  # 0 .. manager_count-1 are the managers. They are rendered into every VM's
  # cloud-init (worker advertise host, QOD_INTERNAL_URL, HAProxy backends),
  # so they are fixed here rather than left to DHCP.
  subnet_cidr = module.network.vm_subnet_cidr
  vm_ips      = [for i in range(var.worker_count) : cidrhost(local.subnet_cidr, 10 + i)]
  # min(): the topology guard below reports manager_count > worker_count with
  # a clear message instead of slice() failing first.
  manager_ips = slice(local.vm_ips, 0, min(var.manager_count, var.worker_count))
  # Private mode: the load balancer's frontend address in the VM subnet.
  lb_private_ip = cidrhost(local.subnet_cidr, 6)
}

# Hard-fails the plan (not just a warning) when tls_mode = "provided" but the
# certificate material is missing. A `check` block only ever reports a
# warning, so it cannot actually stop `terraform apply`; terraform_data needs
# no provider and exists solely to carry this lifecycle precondition.
resource "terraform_data" "tls_material_guard" {
  input = var.tls_mode

  lifecycle {
    precondition {
      condition     = var.tls_mode != "provided" || (length(var.tls_cert_pem) > 0 && length(var.tls_key_pem) > 0)
      error_message = "tls_mode = \"provided\" requires tls_cert_pem and tls_key_pem."
    }
  }
}

# Managers run on worker VMs, so there can never be more managers than VMs.
# (A cross-variable validation block needs Terraform 1.9; this works on 1.7.)
resource "terraform_data" "topology_guard" {
  input = { workers = var.worker_count, managers = var.manager_count }

  lifecycle {
    precondition {
      condition     = var.manager_count <= var.worker_count
      error_message = "manager_count must not exceed worker_count: every manager runs on a worker VM."
    }
  }
}

# One resource group holds the whole fleet, so teardown is one place.
resource "azurerm_resource_group" "this" {
  name     = "${local.name}-rg"
  location = var.location
}

# The VMs never get public IPs, so the NAT gateway is always on: it is their
# only egress (image pulls, apt, Blob Storage). The PostgreSQL subnet is
# always there: the fleet runs on Flexible Server only.
module "network" {
  source                  = "../modules/network"
  name                    = local.name
  location                = var.location
  resource_group_name     = azurerm_resource_group.this.name
  vnet_cidr               = var.vnet_cidr
  enable_postgres_subnet  = true
  enable_nat              = true
  operator_cidr           = var.operator_cidr
  flightsql_allowed_cidrs = var.flightsql_allowed_cidrs
  rest_ui_public          = var.rest_ui_public
  open_duckdb_port        = true
  # 22 SSH jump from manager 0, 9494 / 31338 clients, 20900 REST and
  # heartbeats, 20901 node verdict callbacks, 21900 the node port, 21901 the
  # node exchange port (nodes stream a distributed query's rows to each other).
  vm_subnet_ports = ["22", "9494", "20900", "20901", "21900", "21901", "31338"]
}

module "postgres" {
  source              = "../modules/postgres"
  name                = local.name
  location            = var.location
  resource_group_name = azurerm_resource_group.this.name
  vnet_id             = module.network.vnet_id
  subnet_id           = module.network.postgres_subnet_id
  pg_version          = var.db_version
  sku_name            = var.db_sku
  storage_mb          = var.db_storage_mb
}

module "storage" {
  source              = "../modules/storage"
  name                = local.name
  location            = var.location
  resource_group_name = azurerm_resource_group.this.name
}

# self-signed (default): ONE certificate for the whole fleet, generated here
# and installed on every manager like a provided one. The load balancer sends
# a client to any manager, so a client that pins the certificate (DuckDB's
# ssl_fingerprint) must get the same one from each. Same shape as QoD's own
# self-signed certificate: RSA, PKCS#8 key, localhost / 127.0.0.1, 10 years.
resource "tls_private_key" "fleet" {
  count     = var.tls_mode == "self-signed" ? 1 : 0
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_self_signed_cert" "fleet" {
  count           = var.tls_mode == "self-signed" ? 1 : 0
  private_key_pem = tls_private_key.fleet[0].private_key_pem

  subject {
    common_name = "localhost"
  }
  dns_names             = ["localhost"]
  ip_addresses          = ["127.0.0.1"]
  validity_period_hours = 87600
  allowed_uses          = ["digital_signature", "key_encipherment", "server_auth"]
}

locals {
  tls_cert_pem = var.tls_mode == "provided" ? var.tls_cert_pem : tls_self_signed_cert.fleet[0].cert_pem
  tls_key_pem  = var.tls_mode == "provided" ? var.tls_key_pem : tls_private_key.fleet[0].private_key_pem_pkcs8
}

resource "random_password" "jwt_secret" {
  length  = 48
  special = false
}

# Shared secret every worker heartbeat carries (QOD_FLEET_JOIN_TOKEN).
resource "random_password" "join_token" {
  length  = 48
  special = false
}

module "vms" {
  source              = "../modules/fleet-vm"
  name                = local.name
  location            = var.location
  resource_group_name = azurerm_resource_group.this.name
  subnet_id           = module.network.vm_subnet_id
  private_ips         = local.vm_ips
  vm_size             = var.vm_size
  ssh_public_key      = var.ssh_public_key

  user_data = [for i in range(var.worker_count) : templatefile("${path.module}/templates/cloud-init.sh.tftpl", {
    index                        = i
    is_manager                   = i < var.manager_count
    vm_ip                        = local.vm_ips[i]
    fleet_name                   = "${local.name}-w${i}"
    manager_ips                  = local.manager_ips
    subnet_cidr                  = local.subnet_cidr
    join_token                   = random_password.join_token.result
    qod_image                    = var.qod_image
    qod_version                  = var.qod_version
    haproxy_image                = var.haproxy_image
    pg_host                      = module.postgres.host
    pg_port                      = module.postgres.port
    pg_user                      = module.postgres.username
    pg_password                  = module.postgres.password
    azure_connection_string      = module.storage.connection_string
    azure_container              = module.storage.container
    session_jwt_secret           = random_password.jwt_secret.result
    admin_username               = var.admin_username
    admin_password               = var.admin_password
    duckdb_memory_fraction       = var.duckdb_memory_fraction
    maintenance_enabled          = var.maintenance_enabled
    maintenance_min_interval_min = var.maintenance_min_interval_min
    tls_mode                     = var.tls_mode
    tls_cert_pem                 = local.tls_cert_pem
    tls_key_pem                  = local.tls_key_pem
  })]
}

module "lb" {
  source                = "../modules/fleet-lb"
  name                  = local.name
  location              = var.location
  resource_group_name   = azurerm_resource_group.this.name
  public                = local.public
  subnet_id             = module.network.vm_subnet_id
  private_frontend_ip   = local.lb_private_ip
  manager_count         = min(var.manager_count, var.worker_count)
  manager_nic_ids       = module.vms.nic_ids
  ip_configuration_name = module.vms.ip_configuration_name
  rest_ui_public        = var.rest_ui_public
}
