output "bucket" {
  value = google_storage_bucket.ducklake.name
}

output "access_id" {
  description = "HMAC access id (QOD_S3_ACCESS_KEY_ID)"
  value       = google_storage_hmac_key.ducklake.access_id
  sensitive   = true
}

output "secret" {
  description = "HMAC secret (QOD_S3_SECRET_ACCESS_KEY)"
  value       = google_storage_hmac_key.ducklake.secret
  sensitive   = true
}
