locals {
  name   = var.name_prefix
  public = var.network_mode == "public"

  # The network module carves its private subnets as cidrsubnet(vpc, 8, 2 + i)
  # (i = 0, 1, one per AZ). VM i lives in private subnet i % 2, at host 10 + i:
  # its address is fixed before anything exists, so every VM's cloud-init can
  # name every manager (HAProxy backends, QOD_INTERNAL_URL).
  private_subnet_cidrs = [for i in range(2) : cidrsubnet(var.vpc_cidr, 8, 2 + i)]
  # Benchmark: with express_enabled every VM sits in private subnet 0 (the
  # directory bucket's AZ).
  vm_subnet = [for i in range(var.worker_count) : var.express_enabled ? 0 : i % 2]
  vm_ips    = [for i in range(var.worker_count) : cidrhost(local.private_subnet_cidrs[local.vm_subnet[i]], 10 + i)]
  # min(): a manager_count above worker_count is reported by the guard below,
  # not by a slice() out-of-range error.
  managers    = min(var.manager_count, var.worker_count)
  manager_ips = slice(local.vm_ips, 0, local.managers)
}

# Plan-time guards that a variable validation cannot express (they compare two
# variables, or need certificate material).
resource "terraform_data" "guards" {
  input = [var.worker_count, var.manager_count, var.tls_mode]

  lifecycle {
    precondition {
      condition     = var.manager_count <= var.worker_count
      error_message = "manager_count must not exceed worker_count: managers run on worker VMs."
    }
    precondition {
      condition     = var.tls_mode != "provided" || (length(var.tls_cert_pem) > 0 && length(var.tls_key_pem) > 0)
      error_message = "tls_mode = \"provided\" requires tls_cert_pem and tls_key_pem."
    }
  }
}

# Two public subnets (NLB, NAT gateway) and two private subnets (VMs, RDS),
# one NAT gateway, and the free S3 gateway endpoint so bucket traffic skips it.
module "network" {
  source                 = "../modules/network"
  name                   = local.name
  vpc_cidr               = var.vpc_cidr
  enable_private_subnets = true
}

module "security" {
  source                  = "../modules/fleet-security"
  name                    = local.name
  vpc_id                  = module.network.vpc_id
  vpc_cidr                = var.vpc_cidr
  operator_cidr           = var.operator_cidr
  flightsql_allowed_cidrs = var.flightsql_allowed_cidrs
  rest_ui_public          = var.rest_ui_public
}

module "rds" {
  source     = "../modules/rds"
  name       = local.name
  subnet_ids = module.network.private_subnet_ids
  # The zone of VM 0, the manager the benchmark calls: planning a query reads the
  # catalog in many round trips, so a zone picked by AWS changes the times per run.
  availability_zone   = module.network.private_subnet_azs[0]
  sg_id               = module.security.rds_sg_id
  instance_class      = var.db_instance_class
  username            = var.db_username
  allocated_storage   = var.db_allocated_storage
  skip_final_snapshot = var.db_skip_final_snapshot
}

module "s3" {
  source = "../modules/s3"
  name   = local.name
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

# Shared secret of every fleet heartbeat (workers -> managers).
resource "random_password" "join_token" {
  length  = 48
  special = false
}

locals {
  user_data = [for i in range(var.worker_count) : templatefile("${path.module}/templates/cloud-init.sh.tftpl", {
    index                        = i
    is_manager                   = i < local.managers
    name_prefix                  = local.name
    vm_ip                        = local.vm_ips[i]
    manager_ips                  = local.manager_ips
    fleet_cidrs                  = join(",", local.private_subnet_cidrs)
    qod_image                    = var.qod_image
    qod_version                  = var.qod_version
    haproxy_image                = var.haproxy_image
    region                       = var.region
    pg_host                      = module.rds.host
    pg_port                      = module.rds.port
    pg_user                      = module.rds.username
    pg_password                  = module.rds.password
    s3_bucket                    = module.s3.bucket
    s3_access_key_id             = module.s3.access_key_id
    s3_secret_access_key         = module.s3.secret_access_key
    session_jwt_secret           = random_password.jwt_secret.result
    join_token                   = random_password.join_token.result
    admin_username               = var.admin_username
    admin_password               = var.admin_password
    duckdb_memory_fraction       = var.duckdb_memory_fraction
    maintenance_enabled          = var.maintenance_enabled
    maintenance_min_interval_min = var.maintenance_min_interval_min
    tls_mode                     = var.tls_mode
    tls_cert_pem                 = local.tls_cert_pem
    tls_key_pem                  = local.tls_key_pem
    ecr_registry                 = var.ecr_registry
  })]
}

module "vms" {
  source               = "../modules/fleet-vm"
  name                 = local.name
  instance_type        = var.instance_type
  sg_id                = module.security.vm_sg_id
  ssh_public_key       = var.ssh_public_key
  vm_count             = var.worker_count
  manager_count        = local.managers
  subnet_ids           = [for i in range(var.worker_count) : module.network.private_subnet_ids[local.vm_subnet[i]]]
  private_ips          = local.vm_ips
  user_data            = local.user_data
  ami_arch             = var.ami_arch
  iam_instance_profile = aws_iam_instance_profile.vm.name

  depends_on = [terraform_data.guards]
}

# Client entry point: internet-facing in public mode (public subnets),
# internal in private mode (private subnets).
module "nlb" {
  source               = "../modules/fleet-nlb"
  name                 = local.name
  internal             = !local.public
  subnet_ids           = local.public ? module.network.public_subnet_ids : module.network.private_subnet_ids
  vpc_id               = module.network.vpc_id
  manager_count        = local.managers
  manager_instance_ids = slice(module.vms.instance_ids, 0, local.managers)
  rest_ui_public       = var.rest_ui_public
}

# Engine benchmark (local branch): the VMs pull the image from a private ECR
# repository through the instance profile, and a runner VM in private subnet 0
# drives the benchmark.
resource "aws_iam_role" "vm" {
  name = "${local.name}-fleet-vm"
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "sts:AssumeRole", Principal = { Service = "ec2.amazonaws.com" } }]
  })
}

resource "aws_iam_role_policy_attachment" "vm_ecr" {
  role       = aws_iam_role.vm.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly"
}

resource "aws_iam_instance_profile" "vm" {
  name = "${local.name}-fleet-vm"
  role = aws_iam_role.vm.name
}

resource "aws_instance" "runner" {
  count                       = var.runner_count
  ami                         = module.vms.ami_id
  instance_type               = var.runner_instance_type
  subnet_id                   = module.network.private_subnet_ids[0]
  private_ip                  = cidrhost(local.private_subnet_cidrs[0], 200)
  vpc_security_group_ids      = [module.security.vm_sg_id]
  key_name                    = module.vms.key_name
  associate_public_ip_address = false
  iam_instance_profile        = aws_iam_instance_profile.vm.name

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_size = 60
    volume_type = "gp3"
    encrypted   = true
  }

  tags = {
    Name = "${local.name}-runner"
    Role = "runner"
  }
}
