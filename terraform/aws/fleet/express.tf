# Engine benchmark (local branch): an S3 Express One Zone directory bucket in the
# AZ of private subnet 0, which every VM then sits in (see main.tf's vm_subnet).
# force_destroy: `terraform destroy` empties and deletes it; the long-term copy of
# the data stays in the standard bucket named by express_source_bucket.

variable "express_enabled" {
  description = "Benchmark: an S3 Express One Zone directory bucket, every VM in its AZ"
  type        = bool
  default     = false
}

variable "express_source_bucket" {
  description = "Standard bucket the VMs may read (to copy data into the directory bucket)"
  type        = string
  default     = ""
}

variable "express_source_prefix" {
  description = "Prefix under express_source_bucket the VMs may read"
  type        = string
  default     = ""
}

data "aws_availability_zone" "express" {
  name = module.network.private_subnet_azs[0]
}

locals {
  express_az_id = data.aws_availability_zone.express.zone_id
}

resource "random_id" "express_suffix" {
  count       = var.express_enabled ? 1 : 0
  byte_length = 3
}

resource "aws_s3_directory_bucket" "express" {
  count         = var.express_enabled ? 1 : 0
  bucket        = "${local.name}-bench-${random_id.express_suffix[0].hex}--${local.express_az_id}--x-s3"
  force_destroy = true

  location {
    name = local.express_az_id
    type = "AvailabilityZone"
  }
}

resource "aws_vpc_endpoint" "s3express" {
  count             = var.express_enabled ? 1 : 0
  vpc_id            = module.network.vpc_id
  service_name      = "com.amazonaws.${var.region}.s3express"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = module.network.private_route_table_ids
  tags              = { Name = "${local.name}-s3express-endpoint" }
}

# The VMs and the runner (instance profile): every zonal operation on the
# directory bucket, and reads of the source prefix for the copy.
resource "aws_iam_role_policy" "vm_express" {
  count = var.express_enabled ? 1 : 0
  name  = "${local.name}-express"
  role  = aws_iam_role.vm.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["s3express:CreateSession"], Resource = [aws_s3_directory_bucket.express[0].arn] },
      { Effect = "Allow", Action = ["s3:ListBucket"], Resource = ["arn:aws:s3:::${var.express_source_bucket}"],
      Condition = { StringLike = { "s3:prefix" = [var.express_source_prefix, "${var.express_source_prefix}*"] } } },
      { Effect = "Allow", Action = ["s3:GetObject"], Resource = ["arn:aws:s3:::${var.express_source_bucket}/${var.express_source_prefix}*"] },
    ]
  })
}

# Static keys for the database row's objectStore (the managers hold the stack
# bucket's keys, so the nodes' data secret must come from the row).
resource "aws_iam_user" "express" {
  count = var.express_enabled ? 1 : 0
  name  = "${local.name}-bench-express"
}

resource "aws_iam_user_policy" "express" {
  count = var.express_enabled ? 1 : 0
  name  = "${local.name}-bench-express"
  user  = aws_iam_user.express[0].name
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = ["s3express:CreateSession"], Resource = [aws_s3_directory_bucket.express[0].arn] }]
  })
}

resource "aws_iam_access_key" "express" {
  count = var.express_enabled ? 1 : 0
  user  = aws_iam_user.express[0].name
}

output "express_bucket" {
  value = var.express_enabled ? aws_s3_directory_bucket.express[0].bucket : ""
}

output "express_endpoint" {
  value = "s3express-${local.express_az_id}.${var.region}.amazonaws.com"
}

output "express_key" {
  value     = var.express_enabled ? { id = aws_iam_access_key.express[0].id, secret = aws_iam_access_key.express[0].secret } : null
  sensitive = true
}
