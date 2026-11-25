terraform {
  required_version = ">= 1.5"
  required_providers {
    hostinger = { source = "hostinger/hostinger", version = "~> 0.1" }
  }
}

# Token: hPanel -> VPS -> API (or https://hpanel.hostinger.com/profile/api).
# Pass it via TF_VAR_hostinger_api_token to keep it out of tfvars files.
provider "hostinger" {
  api_token = var.hostinger_api_token
}
