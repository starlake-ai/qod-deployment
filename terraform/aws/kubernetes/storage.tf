locals {
  express = var.object_storage_tier == "high_performance"

  # The directory bucket's AZ, as an AZ id (euw3-az1): AZ names map to
  # different AZs in each account, ids do not.
  express_az_id = data.aws_availability_zone.express.zone_id

  bucket = local.express ? aws_s3_directory_bucket.ducklake[0].bucket : aws_s3_bucket.ducklake[0].bucket

  # S3 Express needs its zonal endpoint and virtual-host addressing (path
  # style fails: the endpoint has no DNS name without the bucket prefix), and
  # a DATA_PATH ending in "/" (directory buckets list only "/"-ended prefixes).
  s3 = {
    endpoint  = local.express ? "https://s3express-${local.express_az_id}.${var.region}.amazonaws.com" : "https://s3.${var.region}.amazonaws.com"
    region    = var.region
    url_style = "vhost"
    use_ssl   = true
  }
  data_path = local.express ? "s3://${local.bucket}/qod/" : "s3://${local.bucket}/qod"
}

data "aws_availability_zone" "express" {
  name = module.network.private_subnet_azs[var.express_subnet_index]
}

resource "random_id" "bucket_suffix" {
  byte_length = 4
}

# --- standard: a general purpose bucket ---------------------------------------------

resource "aws_s3_bucket" "ducklake" {
  count = local.express ? 0 : 1

  bucket        = "${local.name}-ducklake-${random_id.bucket_suffix.hex}"
  force_destroy = var.bucket_force_destroy
  tags          = { Name = "${local.name}-ducklake" }
}

resource "aws_s3_bucket_public_access_block" "ducklake" {
  count = local.express ? 0 : 1

  bucket                  = aws_s3_bucket.ducklake[0].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "ducklake" {
  count = local.express ? 0 : 1

  bucket = aws_s3_bucket.ducklake[0].id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# --- high_performance: an S3 Express One Zone directory bucket -----------------------
# Always private, always encrypted (SSE-S3); the name carries its AZ id.

resource "aws_s3_directory_bucket" "ducklake" {
  count = local.express ? 1 : 0

  bucket        = "${local.name}-ducklake-${random_id.bucket_suffix.hex}--${local.express_az_id}--x-s3"
  force_destroy = var.bucket_force_destroy

  location {
    name = local.express_az_id
    type = "AvailabilityZone"
  }
}

# Zonal endpoint traffic from the private subnets skips the NAT gateway, as
# S3 traffic does through the network module's S3 gateway endpoint. The route
# table comes from the module, not from a lookup by subnet: a data source read
# as soon as the subnet exists found no table, since the association did not
# exist yet ("query returned no results" on a first apply).
resource "aws_vpc_endpoint" "s3express" {
  count = local.express ? 1 : 0

  vpc_id            = module.network.vpc_id
  service_name      = "com.amazonaws.${var.region}.s3express"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = module.network.private_route_table_ids
  tags              = { Name = "${local.name}-s3express-endpoint" }
}

# --- QoD's identity: Pod Identity, no keys ------------------------------------------
# The managers and the query pods share one service account (the chart sets
# it on every query pod). This role reaches the DuckLake bucket and nothing
# else: SQL users run in those pods.

resource "aws_iam_role" "qod" {
  name               = "${local.name}-qod-s3"
  assume_role_policy = local.pod_identity_trust["qod"]
}

resource "aws_iam_role_policy" "qod" {
  name = "${local.name}-qod-s3"
  role = aws_iam_role.qod.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = local.express ? [
      # Directory buckets authorize every zonal operation (GET, PUT, multipart
      # upload, list, delete) through s3express:CreateSession on the bucket,
      # also when DuckDB signs with plain SigV4.
      {
        Effect   = "Allow"
        Action   = ["s3express:CreateSession"]
        Resource = [aws_s3_directory_bucket.ducklake[0].arn]
      },
      ] : [
      {
        Effect   = "Allow"
        Action   = ["s3:ListBucket", "s3:GetBucketLocation"]
        Resource = [aws_s3_bucket.ducklake[0].arn]
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload"]
        Resource = ["${aws_s3_bucket.ducklake[0].arn}/*"]
      },
    ]
  })
}

resource "aws_eks_pod_identity_association" "qod" {
  cluster_name    = aws_eks_cluster.this.name
  namespace       = module.qod.service_account.namespace
  service_account = module.qod.service_account.name
  role_arn        = aws_iam_role.qod.arn
}
