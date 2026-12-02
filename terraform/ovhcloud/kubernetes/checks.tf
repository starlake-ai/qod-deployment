locals {
  # MKS plans per region (docs.ovhcloud.com, MKS plans, 2026-11): every other
  # MKS region runs the Free plan only. The 3-AZ regions need a zone per pool.
  standard_regions = ["RBX-A", "EU-WEST-PAR", "EU-SOUTH-MIL", "AP-SOUTH-MUM-1"]
  multi_az_regions = ["EU-WEST-PAR", "EU-SOUTH-MIL"]
  # Object Storage regions without the High Performance class (the 3-AZ ones).
  no_high_perf_s3 = ["eu-west-par", "eu-south-mil"]
}

resource "terraform_data" "inputs" {
  lifecycle {
    precondition {
      condition     = (var.plan == "standard") == contains(local.standard_regions, var.region)
      error_message = "plan = \"standard\" runs in ${join(", ", local.standard_regions)} only, and those regions offer no Free plan."
    }
    precondition {
      condition     = (var.availability_zone != "") == contains(local.multi_az_regions, var.region)
      error_message = "availability_zone is required in ${join(" and ", local.multi_az_regions)} (for example eu-west-par-a), and only there."
    }
    precondition {
      condition     = var.object_storage_tier != "high_performance" || !contains(local.no_high_perf_s3, var.s3_region)
      error_message = "object_storage_tier = \"high_performance\" is not offered in ${join(" and ", local.no_high_perf_s3)}: use \"standard\" there."
    }
    precondition {
      condition     = (var.telemetry_ldp == null) == (var.telemetry_ldp_token == "")
      error_message = "telemetry_ldp and telemetry_ldp_token go together: set both to ship logs to Logs Data Platform, or neither."
    }
    precondition {
      condition     = var.telemetry_ldp == null || var.telemetry_destination == "ovh"
      error_message = "telemetry_ldp needs telemetry_destination = \"ovh\"."
    }
  }
}
