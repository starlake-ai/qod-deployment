terraform {
  required_version = ">= 1.12"

  required_providers {
    google = {
      source = "hashicorp/google"
      # The pin of the repo's newest GCP stack (cloud-run). Also needed here:
      # google_container_cluster's control_plane_endpoints_config and clusters
      # without a default node pool.
      version = "~> 8.0"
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
    time = {
      source  = "hashicorp/time"
      version = "~> 0.13"
    }
  }
}

# Credentials come from the environment, never from tfvars: Application
# Default Credentials (gcloud auth application-default login) or a key file
# named by GOOGLE_APPLICATION_CREDENTIALS.
provider "google" {
  project        = var.project
  region         = var.region
  default_labels = var.labels
}

# The cluster is created in this same apply. Terraform reaches its API through
# the public endpoint, which master_authorized_networks_config opens to
# operator_cidr and api_authorized_cidrs only, with an access token of the
# credentials above (valid one hour).
data "google_client_config" "this" {}

locals {
  cluster_host = "https://${google_container_cluster.this.endpoint}"
  # GKE always returns master_auth; only a mocked plan (terraform test) leaves
  # the block empty.
  cluster_ca = try(base64decode(google_container_cluster.this.master_auth[0].cluster_ca_certificate), null)
}

provider "kubernetes" {
  host                   = local.cluster_host
  token                  = data.google_client_config.this.access_token
  cluster_ca_certificate = local.cluster_ca
}

provider "helm" {
  kubernetes = {
    host                   = local.cluster_host
    token                  = data.google_client_config.this.access_token
    cluster_ca_certificate = local.cluster_ca
  }
}
