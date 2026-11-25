terraform {
  required_version = ">= 1.7"

  required_providers {
    ovh = {
      source  = "ovh/ovh"
      version = "~> 2.0"
    }
    openstack = {
      source  = "terraform-provider-openstack/openstack"
      version = "~> 3.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.0"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }
}

# OVH API credentials come from the environment, never from tfvars:
#   OVH_ENDPOINT, OVH_APPLICATION_KEY, OVH_APPLICATION_SECRET, OVH_CONSUMER_KEY
# (or OVH_ENDPOINT + OVH_ACCESS_TOKEN).
provider "ovh" {}

# OpenStack credentials likewise from the environment: source the OpenRC file
# of a Public Cloud OpenStack user (OS_AUTH_URL, OS_USERNAME, OS_PASSWORD,
# OS_TENANT_ID/OS_PROJECT_ID, OS_REGION_NAME...).
provider "openstack" {}
