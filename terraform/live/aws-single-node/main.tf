# Modules are wired in as later tasks add them.
locals {
  name = var.name_prefix
  # Use the operator-supplied admin password if set, else the generated one.
  admin_password = var.admin_password != "" ? var.admin_password : random_password.admin.result

  # CloudWatch metrics are opt-in: only the "aws" sink needs an instance role
  # that can PutMetricData. The IAM resources below are count-gated on this.
  cloudwatch_enabled = var.metrics_sink == "aws"
}

# ---- Instance role for the manager to push CloudWatch metrics (opt-in) -----
resource "aws_iam_role" "cloudwatch" {
  count = local.cloudwatch_enabled ? 1 : 0
  name  = "${local.name}-manager-cloudwatch"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "cloudwatch" {
  count = local.cloudwatch_enabled ? 1 : 0
  name  = "cloudwatch-put-metric-data"
  role  = aws_iam_role.cloudwatch[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "cloudwatch:PutMetricData"
      Resource = "*"
    }]
  })
}

resource "aws_iam_instance_profile" "cloudwatch" {
  count = local.cloudwatch_enabled ? 1 : 0
  name  = "${local.name}-manager-cloudwatch"
  role  = aws_iam_role.cloudwatch[0].name
}

module "network" {
  source   = "../../modules/aws/network"
  name     = local.name
  vpc_cidr = var.vpc_cidr
}

module "security" {
  source        = "../../modules/aws/security"
  name          = local.name
  vpc_id        = module.network.vpc_id
  operator_cidr = var.operator_cidr
}

module "rds" {
  source              = "../../modules/aws/rds"
  name                = local.name
  subnet_ids          = module.network.public_subnet_ids
  sg_id               = module.security.rds_sg_id
  instance_class      = var.db_instance_class
  username            = var.db_username
  allocated_storage   = var.db_allocated_storage
  skip_final_snapshot = var.db_skip_final_snapshot
}

# DuckLake parquet storage. Only provisioned when ducklake_storage = "s3";
# with "nvme" (the default) data lives on the instance's local NVMe / root disk.
module "s3" {
  source = "../../modules/aws/s3"
  count  = var.ducklake_storage == "s3" ? 1 : 0
  name   = local.name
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

module "instance" {
  source                = "../../modules/aws/instance"
  name                  = local.name
  subnet_id             = module.network.public_subnet_ids[0]
  sg_id                 = module.security.ec2_sg_id
  instance_type         = var.instance_type
  ssh_public_key        = var.ssh_public_key
  instance_profile_name = local.cloudwatch_enabled ? aws_iam_instance_profile.cloudwatch[0].name : ""

  user_data = templatefile("${path.module}/templates/user-data.sh.tftpl", {
    qod_version           = var.qod_version
    qod_repo_url          = var.qod_repo_url
    region                = var.region
    pg_host               = module.rds.host
    pg_port               = module.rds.port
    pg_user               = module.rds.username
    pg_password           = module.rds.password
    ducklake_storage      = var.ducklake_storage
    s3_bucket             = var.ducklake_storage == "s3" ? module.s3[0].bucket : ""
    s3_access_key_id      = var.ducklake_storage == "s3" ? module.s3[0].access_key_id : ""
    s3_secret_access_key  = var.ducklake_storage == "s3" ? module.s3[0].secret_access_key : ""
    api_key               = random_password.api_key.result
    session_jwt_secret    = random_password.jwt_secret.result
    admin_username        = var.admin_username
    admin_password        = local.admin_password
    nuke_on_first_boot    = var.nuke_on_first_boot
    load_tpch_scale       = var.load_tpch_scale
    load_tpcds_scale      = var.load_tpcds_scale
    metrics_sink          = var.metrics_sink
    metrics_aws_namespace = var.metrics_aws_namespace
    metrics_aws_step_sec  = var.metrics_aws_step_sec
  })
}
