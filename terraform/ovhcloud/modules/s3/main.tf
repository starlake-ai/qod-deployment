terraform {
  required_providers {
    ovh    = { source = "ovh/ovh" }
    random = { source = "hashicorp/random" }
  }
}

# Random suffix: bucket names are region-global per storage cluster, and a
# predictable name would collide across customers following the same guide.
resource "random_id" "bucket" {
  byte_length = 4
}

# The storage API takes the region in upper case (GRA): it refuses "gra" with
# "Invalid region parameter". The S3 endpoints keep it in lower case. Buckets
# created before this hold "gra" in their state, and region_name forces
# replacement: ignore_changes keeps them and their files (a create always
# uses the upper case). Their refresh fails on "gra": see the README's
# migration steps.
resource "ovh_cloud_project_storage" "ducklake" {
  service_name = var.service_name
  region_name  = upper(var.s3_region)
  name         = "${var.name}-ducklake-${random_id.bucket.hex}"

  versioning = {
    status = "disabled"
  }

  lifecycle {
    ignore_changes = [region_name]
  }
}

# Dedicated S3 identity for QoD, scoped by policy to the single bucket
# (SR-5): the credential below can touch this bucket and nothing else in
# the project.
resource "ovh_cloud_project_user" "s3" {
  service_name = var.service_name
  description  = "${var.name} ducklake S3 access (terraform-managed)"
  role_names   = ["objectstore_operator"]
}

resource "ovh_cloud_project_user_s3_credential" "s3" {
  service_name = var.service_name
  user_id      = ovh_cloud_project_user.s3.id
}

resource "ovh_cloud_project_user_s3_policy" "s3" {
  service_name = var.service_name
  user_id      = ovh_cloud_project_user.s3.id
  policy = jsonencode({
    Statement = [{
      Sid    = "QodDucklakeRW"
      Effect = "Allow"
      Action = [
        "s3:GetObject",
        "s3:PutObject",
        "s3:DeleteObject",
        "s3:ListBucket",
        "s3:ListMultipartUploadParts",
        "s3:ListBucketMultipartUploads",
        "s3:AbortMultipartUpload",
        "s3:GetBucketLocation"
      ]
      Resource = [
        "arn:aws:s3:::${ovh_cloud_project_storage.ducklake.name}",
        "arn:aws:s3:::${ovh_cloud_project_storage.ducklake.name}/*"
      ]
    }]
  })
}
