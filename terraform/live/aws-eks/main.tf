locals {
  name           = var.name_prefix
  admin_password = var.admin_password != "" ? var.admin_password : random_password.admin.result
  # The app repo is a sibling of this repo; the chart lives inside it.
  chart_path = var.chart_path != "" ? var.chart_path : abspath("${path.root}/../../../../quack-on-demand/charts/quack-on-demand")
}

module "network" {
  source                 = "../../modules/aws/network"
  name                   = local.name
  vpc_cidr               = var.vpc_cidr
  enable_private_subnets = true
  cluster_name           = local.name
}

module "eks" {
  source                       = "../../modules/aws/eks"
  name                         = local.name
  cluster_version              = var.cluster_version
  subnet_ids                   = module.network.private_subnet_ids
  public_subnet_ids            = module.network.public_subnet_ids
  endpoint_public_access_cidrs = [var.operator_cidr]
  instance_types               = var.node_instance_types
  node_count                   = var.node_count
}

# RDS reachable only from the EKS nodes (the cluster security group attached
# to managed-node-group instances).
resource "aws_security_group" "rds" {
  name        = "${local.name}-eks-rds"
  description = "RDS PostgreSQL reachable only from the EKS nodes"
  vpc_id      = module.network.vpc_id

  ingress {
    description     = "PostgreSQL from EKS nodes"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [module.eks.node_security_group_id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "${local.name}-eks-rds" }
}

module "rds" {
  source              = "../../modules/aws/rds"
  name                = local.name
  subnet_ids          = module.network.private_subnet_ids
  sg_id               = aws_security_group.rds.id
  instance_class      = var.db_instance_class
  username            = var.db_username
  skip_final_snapshot = var.db_skip_final_snapshot
}

module "s3" {
  source         = "../../modules/aws/s3"
  name           = local.name
  access_logging = var.s3_access_logging
}

resource "random_password" "api_key" {
  length  = 40
  special = false
}

resource "random_password" "admin" {
  length  = 20
  special = false
}

module "qod_release" {
  source = "../../modules/aws/qod-release"

  chart_path        = local.chart_path
  manager_image_tag = var.manager_image_tag
  node_image        = var.node_image

  pg_host     = module.rds.host
  pg_port     = module.rds.port
  pg_user     = module.rds.username
  pg_password = module.rds.password

  s3_bucket            = module.s3.bucket
  s3_region            = var.region
  s3_access_key_id     = module.s3.access_key_id
  s3_secret_access_key = module.s3.secret_access_key

  admin_username = var.admin_username
  admin_password = local.admin_password
  api_key        = random_password.api_key.result

  node_default_cpu    = var.node_default_cpu
  node_default_memory = var.node_default_memory

  flightsql_tls_existing_secret = var.flightsql_tls_existing_secret
  flightsql_tls_cert_key        = var.flightsql_tls_cert_key
  flightsql_tls_key_key         = var.flightsql_tls_key_key

  routing_cache_aware = var.routing_cache_aware
}
