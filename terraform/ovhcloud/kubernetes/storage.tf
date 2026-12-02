# Bucket, a dedicated S3 user and keys whose policy covers this bucket only.
module "s3" {
  source = "../modules/s3"

  service_name = var.service_name
  s3_region    = var.s3_region
  name         = var.name
}

locals {
  # High Performance is a per-object class, chosen by the endpoint: DuckDB sends
  # no storage class, and an object written through perf lands in High
  # Performance (through io, in Standard). OVH keeps perf "for backward
  # compatibility"; the same bucket and keys serve both endpoints.
  s3 = {
    endpoint  = var.object_storage_tier == "high_performance" ? "https://s3.${var.s3_region}.perf.cloud.ovh.net" : module.s3.endpoint
    region    = var.s3_region
    url_style = "vhost"
    use_ssl   = true
  }
  data_path = "s3://${module.s3.bucket}/qod"
}
