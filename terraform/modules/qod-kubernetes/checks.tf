# Rules that span several variables. Terraform 1.7 validations cannot read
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
      condition     = var.telemetry_destination != "otlp" || var.telemetry_otlp != null
      error_message = "telemetry_destination = \"otlp\" needs telemetry_otlp = { endpoint = \"https://...\" }."
    }
    precondition {
      condition     = var.telemetry_destination != "remote_write" || var.telemetry_remote_write != null
      error_message = "telemetry_destination = \"remote_write\" needs telemetry_remote_write = { url = \"https://...\" }."
    }
  }
}
