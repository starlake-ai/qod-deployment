output "bucket" {
  value = aws_s3_bucket.ducklake.bucket
}

output "access_key_id" {
  value     = aws_iam_access_key.ducklake.id
  sensitive = true
}

output "secret_access_key" {
  value     = aws_iam_access_key.ducklake.secret
  sensitive = true
}
