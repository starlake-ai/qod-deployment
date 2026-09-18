output "bucket" {
  value = ovh_cloud_project_storage.ducklake.name
}

output "endpoint" {
  description = "OVH S3-compatible endpoint for this region (FR-15)"
  value       = "https://s3.${var.s3_region}.io.cloud.ovh.net"
}

output "region" {
  value = var.s3_region
}

output "access_key_id" {
  value     = ovh_cloud_project_user_s3_credential.s3.access_key_id
  sensitive = true
}

output "secret_access_key" {
  value     = ovh_cloud_project_user_s3_credential.s3.secret_access_key
  sensitive = true
}
