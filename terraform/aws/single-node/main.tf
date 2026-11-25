locals {
  name = var.name_prefix
  # Use the operator-supplied admin password if set, else the generated one.
  admin_password = var.admin_password != "" ? var.admin_password : random_password.admin.result

  managed_pg = var.postgres_mode == "managed"
  use_s3     = var.ducklake_storage == "s3"
  public     = var.network_mode == "public"
  # Either local mode needs the persistent data volume.
  data_volume = !local.managed_pg || !local.use_s3

  # Private mode puts the instance (and RDS) in the private subnets behind the
  # NAT gateway; public mode keeps the original public-only layout.
  subnet_ids = local.public ? module.network.public_subnet_ids : module.network.private_subnet_ids
  subnet_azs = local.public ? module.network.public_subnet_azs : module.network.private_subnet_azs
}

module "network" {
  source                 = "../modules/network"
  name                   = local.name
  vpc_cidr               = var.vpc_cidr
  enable_private_subnets = !local.public
}

module "security" {
  source                = "../modules/security"
  name                  = local.name
  vpc_id                = module.network.vpc_id
  operator_cidr         = var.operator_cidr
  public_ingress        = local.public
  private_ingress_cidrs = concat([var.vpc_cidr], var.private_access_cidrs)
}

module "rds" {
  source              = "../modules/rds"
  count               = local.managed_pg ? 1 : 0
  name                = local.name
  subnet_ids          = local.subnet_ids
  sg_id               = module.security.rds_sg_id
  instance_class      = var.db_instance_class
  username            = var.db_username
  allocated_storage   = var.db_allocated_storage
  skip_final_snapshot = var.db_skip_final_snapshot
}

# DuckLake parquet storage. Only provisioned when ducklake_storage = "s3";
# with "local" data lives on the persistent EBS data volume.
module "s3" {
  source         = "../modules/s3"
  count          = local.use_s3 ? 1 : 0
  name           = local.name
  access_logging = var.s3_access_logging
}

module "data_volume" {
  source            = "../modules/data-volume"
  count             = local.data_volume ? 1 : 0
  name              = local.name
  availability_zone = local.subnet_azs[0]
  size_gb           = var.data_volume_size_gb
  type              = var.data_volume_type
}

resource "random_password" "api_key" {
  length  = 40
  special = false
}

resource "random_password" "jwt_secret" {
  length  = 48
  special = false
}

resource "random_password" "admin" {
  length  = 20
  special = false
}

# Password of the local PostgreSQL superuser (postgres_mode = "local"). It
# only ever listens on 127.0.0.1, but it still gets a real secret.
resource "random_password" "local_pg" {
  count   = local.managed_pg ? 0 : 1
  length  = 32
  special = false
}

module "instance" {
  source             = "../modules/instance"
  name               = local.name
  subnet_id          = local.subnet_ids[0]
  sg_id              = module.security.ec2_sg_id
  instance_type      = var.instance_type
  ssh_public_key     = var.ssh_public_key
  public             = local.public
  attach_data_volume = local.data_volume
  data_volume_id     = local.data_volume ? module.data_volume[0].id : ""

  user_data = templatefile("${path.module}/templates/user-data.sh.tftpl", {
    qod_image            = var.qod_image
    qod_version          = var.qod_version
    local_postgres_image = var.local_postgres_image
    region               = var.region
    postgres_mode        = var.postgres_mode
    ducklake_storage     = var.ducklake_storage
    data_volume_id       = local.data_volume ? module.data_volume[0].id : ""
    pg_host              = local.managed_pg ? module.rds[0].host : "127.0.0.1"
    pg_port              = local.managed_pg ? module.rds[0].port : 5432
    pg_user              = local.managed_pg ? module.rds[0].username : "qod"
    pg_password          = local.managed_pg ? module.rds[0].password : random_password.local_pg[0].result
    s3_bucket            = local.use_s3 ? module.s3[0].bucket : ""
    s3_access_key_id     = local.use_s3 ? module.s3[0].access_key_id : ""
    s3_secret_access_key = local.use_s3 ? module.s3[0].secret_access_key : ""
    api_key              = random_password.api_key.result
    session_jwt_secret   = random_password.jwt_secret.result
    admin_username       = var.admin_username
    admin_password       = local.admin_password
    nuke_on_first_boot   = var.nuke_on_first_boot
    demo_profile         = var.demo_profile
    load_tpch_scale      = var.load_tpch_scale
    load_tpcds_scale     = var.load_tpcds_scale
  })
}
