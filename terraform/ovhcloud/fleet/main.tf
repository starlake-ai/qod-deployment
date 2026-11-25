locals {
  name   = var.name_prefix
  public = var.network_mode == "public"
  cidr   = var.private_network_cidr

  # Fixed addresses: .5 the load balancer, .10 + i VM i. DHCP (gateway,
  # database nodes, load balancer ports) hands out .100 and up.
  vip_address = cidrhost(local.cidr, 5)
  vm_ips      = [for i in range(var.worker_count) : cidrhost(local.cidr, 10 + i)]
  manager_ips = [for i in range(var.manager_count) : cidrhost(local.cidr, 10 + i)]
}

# Hard-fails the plan when tls_mode = "provided" lacks its material, or when
# there are more managers than VMs to put them on. A `check` block only warns;
# terraform_data carries real lifecycle preconditions.
resource "terraform_data" "tls_material_guard" {
  input = var.tls_mode

  lifecycle {
    precondition {
      condition     = var.tls_mode != "provided" || (length(var.tls_cert_pem) > 0 && length(var.tls_key_pem) > 0)
      error_message = "tls_mode = \"provided\" requires tls_cert_pem and tls_key_pem."
    }
  }
}

resource "terraform_data" "fleet_size_guard" {
  input = [var.worker_count, var.manager_count]

  lifecycle {
    precondition {
      condition     = var.manager_count <= var.worker_count
      error_message = "manager_count must not exceed worker_count: managers run on the first manager_count VMs."
    }
  }
}

# Private network with a Public Cloud Gateway: the VMs have no Ext-Net NIC,
# so the gateway is their only egress and the router the load balancer's
# floating IP needs.
module "network" {
  source          = "../modules/network"
  service_name    = var.service_name
  region          = var.region
  name            = local.name
  cidr            = local.cidr
  enable_gateway  = true
  gateway_model   = var.gateway_model
  vlan_id         = var.vlan_id
  dhcp_pool_start = cidrhost(local.cidr, 100)
  dhcp_pool_end   = cidrhost(local.cidr, -2)
}

module "security" {
  source      = "../modules/fleet-security"
  name        = local.name
  subnet_cidr = local.cidr
}

# QoD connects as avnadmin (CREATEDB); managers create the `postgres`
# maintenance database on first start (qod-ensure-admin-db).
module "postgres" {
  source               = "../modules/postgres"
  service_name         = var.service_name
  region               = var.region
  name                 = local.name
  plan                 = var.db_plan
  flavor               = var.db_flavor
  pg_version           = var.db_version
  deletion_protection  = var.db_deletion_protection
  port_override        = var.db_port_override
  network_openstack_id = module.network.network_openstack_id
  subnet_id            = module.network.subnet_id
}

module "s3" {
  source       = "../modules/s3"
  service_name = var.service_name
  s3_region    = var.s3_region
  name         = local.name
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

# Shared secret every fleet heartbeat carries.
resource "random_password" "fleet_join_token" {
  length  = 48
  special = false
}

locals {
  user_data = [
    for i in range(var.worker_count) : templatefile("${path.module}/templates/cloud-init.sh.tftpl", {
      index                        = i
      is_manager                   = i < var.manager_count
      vm_ip                        = local.vm_ips[i]
      manager_ips                  = local.manager_ips
      fleet_name                   = "${local.name}-w${i}"
      subnet_cidr                  = local.cidr
      fleet_join_token             = random_password.fleet_join_token.result
      qod_image                    = var.qod_image
      qod_version                  = var.qod_version
      haproxy_image                = var.haproxy_image
      pg_host                      = module.postgres.host
      pg_port                      = module.postgres.port
      pg_user                      = module.postgres.username
      pg_password                  = module.postgres.password
      s3_bucket                    = module.s3.bucket
      s3_endpoint                  = module.s3.endpoint
      s3_region                    = module.s3.region
      s3_access_key_id             = module.s3.access_key_id
      s3_secret_access_key         = module.s3.secret_access_key
      session_jwt_secret           = random_password.jwt_secret.result
      admin_username               = var.admin_username
      admin_password               = var.admin_password
      duckdb_memory_fraction       = var.duckdb_memory_fraction
      maintenance_enabled          = var.maintenance_enabled
      maintenance_min_interval_min = var.maintenance_min_interval_min
      tls_mode                     = var.tls_mode
      tls_cert_pem                 = local.tls_cert_pem
      tls_key_pem                  = local.tls_key_pem
    })
  ]
}

module "vms" {
  source               = "../modules/fleet-vm"
  name                 = local.name
  flavor               = var.instance_flavor
  image_name           = var.image_name
  ssh_public_key       = var.ssh_public_key
  secgroup_name        = module.security.secgroup_name
  network_openstack_id = module.network.network_openstack_id
  ips                  = local.vm_ips
  user_data            = local.user_data

  # The VMs reach the internet only through the gateway: create it first.
  depends_on = [module.network]
}

module "lb" {
  source                  = "../modules/fleet-lb"
  name                    = local.name
  flavor                  = var.lb_flavor
  network_openstack_id    = module.network.network_openstack_id
  subnet_id               = module.network.subnet_id
  vip_address             = local.vip_address
  manager_ips             = local.manager_ips
  flightsql_allowed_cidrs = var.flightsql_allowed_cidrs
  operator_cidr           = var.operator_cidr
  rest_ui_public          = var.rest_ui_public
  public                  = local.public

  depends_on = [module.network]
}
