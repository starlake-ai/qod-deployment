# Test harness: service account annotations that stay unknown until apply,
# like the Pod Identity or IAM role a cloud stack creates for the very
# service accounts the module outputs. The outputs must stay known.
terraform {
  required_providers {
    random = {
      source  = "hashicorp/random"
      version = "~> 3.0"
    }
  }
}

resource "random_id" "role" {
  byte_length = 4
}

module "qod" {
  source = "../.."

  postgres                              = { host = "pg.example.internal", user = "qod" }
  postgres_password                     = "pg-password-for-tests"
  data_path                             = "s3://qod-test/qod"
  s3                                    = { endpoint = "https://s3.example.com" }
  admin_password                        = "admin-password-for-tests"
  service_account_annotations           = { "example.com/role" = random_id.role.hex }
  telemetry_destination                 = "in_cluster"
  telemetry_service_account_annotations = { "example.com/role" = random_id.role.hex }
}

output "service_account" {
  value = module.qod.service_account
}

output "collector_service_account" {
  value = module.qod.collector_service_account
}
