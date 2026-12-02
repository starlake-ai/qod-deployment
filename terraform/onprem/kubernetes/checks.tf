resource "terraform_data" "inputs" {
  lifecycle {
    precondition {
      condition     = var.distribution != "generic" || var.storage_class != ""
      error_message = "distribution = \"generic\" needs storage_class: there is no class every cluster has."
    }
    precondition {
      condition     = var.object_storage_tier != "high_performance" || var.object_store_mode != "bundled" || var.fast_storage_class != ""
      error_message = "object_storage_tier = \"high_performance\" needs fast_storage_class (an NVMe-backed storage class)."
    }
    precondition {
      condition     = var.postgres_mode != "external" || (var.external_postgres != null && var.external_postgres_password != "")
      error_message = "postgres_mode = \"external\" needs external_postgres and external_postgres_password."
    }
    precondition {
      condition     = var.object_store_mode != "external" || var.external_s3 != null
      error_message = "object_store_mode = \"external\" needs external_s3."
    }
  }
}
