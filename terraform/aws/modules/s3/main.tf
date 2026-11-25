resource "random_id" "bucket_suffix" {
  byte_length = 4
}

resource "aws_s3_bucket" "ducklake" {
  bucket = "${var.name}-ducklake-${random_id.bucket_suffix.hex}"
  tags   = { Name = "${var.name}-ducklake" }
}

resource "aws_s3_bucket_public_access_block" "ducklake" {
  bucket                  = aws_s3_bucket.ducklake.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "ducklake" {
  bucket = aws_s3_bucket.ducklake.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# Static creds: the DuckDB node's CREATE SECRET needs an explicit KEY_ID/SECRET,
# so an IAM user (not an instance role) is the correct fit.
resource "aws_iam_user" "ducklake" {
  name = "${var.name}-ducklake"
}

resource "aws_iam_user_policy" "ducklake" {
  name = "${var.name}-ducklake-s3"
  user = aws_iam_user.ducklake.name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:ListBucket"]
        Resource = [aws_s3_bucket.ducklake.arn]
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
        Resource = ["${aws_s3_bucket.ducklake.arn}/*"]
      }
    ]
  })
}

resource "aws_iam_access_key" "ducklake" {
  user = aws_iam_user.ducklake.name
}

# Server access logging (benchmark ground truth for GET counts / bytes).
# Off by default: log delivery is best-effort and creates a second bucket.
resource "aws_s3_bucket" "logs" {
  count  = var.access_logging ? 1 : 0
  bucket = "${var.name}-ducklake-logs-${random_id.bucket_suffix.hex}"
  tags   = { Name = "${var.name}-ducklake-logs" }
}

resource "aws_s3_bucket_public_access_block" "logs" {
  count                   = var.access_logging ? 1 : 0
  bucket                  = aws_s3_bucket.logs[0].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

data "aws_caller_identity" "current" {}

resource "aws_s3_bucket_policy" "logs" {
  count  = var.access_logging ? 1 : 0
  bucket = aws_s3_bucket.logs[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "S3ServerAccessLogsPolicy"
      Effect    = "Allow"
      Principal = { Service = "logging.s3.amazonaws.com" }
      Action    = "s3:PutObject"
      Resource  = "${aws_s3_bucket.logs[0].arn}/*"
      Condition = {
        StringEquals = {
          "aws:SourceAccount" = data.aws_caller_identity.current.account_id
        }
        ArnLike = { "aws:SourceArn" = aws_s3_bucket.ducklake.arn }
      }
    }]
  })
}

resource "aws_s3_bucket_logging" "ducklake" {
  count         = var.access_logging ? 1 : 0
  bucket        = aws_s3_bucket.ducklake.id
  target_bucket = aws_s3_bucket.logs[0].id
  target_prefix = "access/"
  depends_on    = [aws_s3_bucket_policy.logs]
}
