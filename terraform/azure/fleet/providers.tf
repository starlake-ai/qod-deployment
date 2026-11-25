terraform {
  required_version = ">= 1.7"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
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

# Azure credentials come from the environment, never from tfvars: `az login`
# (or a service principal via ARM_CLIENT_ID / ARM_CLIENT_SECRET /
# ARM_TENANT_ID), and the target subscription in ARM_SUBSCRIPTION_ID, which
# azurerm 4.x requires.
provider "azurerm" {
  features {}
}
