# Rules that span several variables. Terraform validations cannot read
# other variables, so they are preconditions of this no-op resource; a plan
# that breaks one fails before anything is created.
resource "terraform_data" "inputs" {
  lifecycle {
    precondition {
      condition     = !var.rest_ui_public || var.operator_cidr != ""
      error_message = "rest_ui_public = true needs operator_cidr: the admin Service opens to that range only."
    }
    precondition {
      condition     = var.tls_mode != "provided" || (var.tls_cert_pem != "" && var.tls_key_pem != "")
      error_message = "tls_mode = \"provided\" needs both tls_cert_pem and tls_key_pem."
    }
    precondition {
      condition     = (var.s3_access_key == "") == (var.s3_secret_key == "")
      error_message = "Set both s3_access_key and s3_secret_key, or neither (pod identity)."
    }
    precondition {
      condition     = var.s3_static_credentials == null || nonsensitive(var.s3_static_credentials == (var.s3_access_key != ""))
      error_message = "s3_static_credentials must match whether s3_access_key is set."
    }
    precondition {
      condition     = (var.s3 == null) != (var.azure == null)
      error_message = "Set exactly one of s3 (an s3:// data_path) and azure (an az://, azure:// or abfss:// data_path)."
    }
    precondition {
      condition     = !startswith(var.data_path, "s3://") || var.s3 != null
      error_message = "An s3:// data_path needs s3 = { endpoint = \"...\" }."
    }
    precondition {
      condition     = !can(regex("^(az|azure|abfss)://", var.data_path)) || var.azure != null
      error_message = "An az://, azure:// or abfss:// data_path needs azure = { account_name = \"...\", client_id = \"...\" }."
    }
    precondition {
      condition     = var.azure == null || (var.s3_access_key == "" && var.s3_static_credentials != true)
      error_message = "s3_access_key, s3_secret_key and s3_static_credentials are for s3 only: azure signs with Workload Identity."
    }
    precondition {
      # S3 Express One Zone, proven live: the zonal endpoint has no DNS name
      # without the bucket in front (vhost), and DuckLake's data path must end in /.
      condition     = var.s3 == null ? true : (!strcontains(var.s3.endpoint, "s3express-") || (var.s3.url_style == "vhost" && endswith(var.data_path, "/")))
      error_message = "An S3 Express endpoint (s3express-<az-id>.<region>.amazonaws.com) needs s3.url_style = \"vhost\" and a data_path ending in /."
    }
    precondition {
      condition     = var.telemetry_destination != "otlp" || var.telemetry_otlp != null
      error_message = "telemetry_destination = \"otlp\" needs telemetry_otlp = { endpoint = \"https://...\" }."
    }
    precondition {
      condition     = var.telemetry_destination != "remote_write" || var.telemetry_remote_write != null
      error_message = "telemetry_destination = \"remote_write\" needs telemetry_remote_write = { url = \"https://...\" }."
    }
    precondition {
      condition     = var.telemetry_destination != "cloudwatch" || var.telemetry_cloudwatch != null
      error_message = "telemetry_destination = \"cloudwatch\" needs telemetry_cloudwatch = { region = \"...\" }."
    }
    precondition {
      condition     = var.telemetry_destination != "google_cloud" || var.telemetry_google_cloud != null
      error_message = "telemetry_destination = \"google_cloud\" needs telemetry_google_cloud = { project_id = \"...\" }."
    }
    precondition {
      condition     = var.telemetry_destination != "azure_monitor" || (var.telemetry_azure_monitor != null && var.telemetry_app_insights_connection_string != "")
      error_message = "telemetry_destination = \"azure_monitor\" needs telemetry_azure_monitor and telemetry_app_insights_connection_string."
    }
    precondition {
      condition     = (var.telemetry_ldp == null) == (var.telemetry_ldp_token == "")
      error_message = "Set telemetry_ldp and telemetry_ldp_token together."
    }
    precondition {
      condition     = var.telemetry_ldp == null || var.telemetry_destination == "ovh"
      error_message = "telemetry_ldp is for telemetry_destination = \"ovh\" only."
    }
  }
}
