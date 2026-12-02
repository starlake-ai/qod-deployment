# Test harness: calls the module with CIDRs that stay unknown until apply,
# like a cloud stack's private API endpoint or Cloud SQL address.
terraform {
  required_providers {
    random = {
      source  = "hashicorp/random"
      version = "~> 3.0"
    }
  }
}

resource "random_integer" "octet" {
  min = 1
  max = 254
}

locals {
  unknown_cidr = "192.0.2.${random_integer.octet.result}/32"
}

module "qod" {
  source = "../.."

  postgres          = { host = "pg.example.internal", user = "qod", cidr = local.unknown_cidr }
  postgres_password = "pg-password-for-tests"
  data_path         = "s3://qod-test/qod"
  s3                = { endpoint = "https://s3.example.com" }
  admin_password    = "admin-password-for-tests"
  kube_api          = { cidrs = [local.unknown_cidr, "198.51.100.0/24"], ports = [443] }
  extra_egress      = [{ port = 8333, cidrs = [local.unknown_cidr] }]
}

output "namespace" {
  value = module.qod.namespace
}
