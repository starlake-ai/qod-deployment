terraform {
  required_version = ">= 1.12"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 3.0"
    }
    helm = {
      source  = "hashicorp/helm"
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

# Azure credentials come from the environment, never from tfvars: `az login`
# (or a service principal through ARM_CLIENT_ID / ARM_CLIENT_SECRET /
# ARM_TENANT_ID), and the subscription in ARM_SUBSCRIPTION_ID. The identity
# creates role assignments: it needs Owner, or Contributor plus User Access
# Administrator (or Role Based Access Control Administrator), on the
# subscription.
provider "azurerm" {
  # The storage account has shared keys off: Terraform reaches its data plane
  # with Entra ID, and skips the data-plane availability check that would
  # otherwise need a key.
  storage_use_azuread = true

  features {
    storage {
      data_plane_available = false
    }
    # The resource group is the stack's own. Azure adds resources to it by
    # itself (Application Insights creates a "Smart Detection" action group),
    # which would otherwise block `terraform destroy`.
    resource_group {
      prevent_deletion_if_contains_resources = false
    }
  }
}

# The cluster created by this stack. Its API server only accepts
# api_server_cidrs (operator_cidr plus api_server_extra_cidrs): the machine
# running Terraform must be in one of them.
provider "kubernetes" {
  host                   = azurerm_kubernetes_cluster.this.kube_config[0].host
  client_certificate     = base64decode(azurerm_kubernetes_cluster.this.kube_config[0].client_certificate)
  client_key             = base64decode(azurerm_kubernetes_cluster.this.kube_config[0].client_key)
  cluster_ca_certificate = base64decode(azurerm_kubernetes_cluster.this.kube_config[0].cluster_ca_certificate)
}

provider "helm" {
  kubernetes = {
    host                   = azurerm_kubernetes_cluster.this.kube_config[0].host
    client_certificate     = base64decode(azurerm_kubernetes_cluster.this.kube_config[0].client_certificate)
    client_key             = base64decode(azurerm_kubernetes_cluster.this.kube_config[0].client_key)
    cluster_ca_certificate = base64decode(azurerm_kubernetes_cluster.this.kube_config[0].cluster_ca_certificate)
  }
}
