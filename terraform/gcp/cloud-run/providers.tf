terraform {
  required_version = ">= 1.7"

  required_providers {
    google = {
      source = "hashicorp/google"
      # 8.x: the first major whose Cloud Run v2 schema accepts an ephemeral
      # disk (empty_dir medium = "DISK"); 6.x knows only "MEMORY".
      version = "~> 8.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.0"
    }
  }
}

# Credentials come from the environment, never from tfvars: Application
# Default Credentials (`gcloud auth application-default login`) or a key file
# named by GOOGLE_APPLICATION_CREDENTIALS.
provider "google" {
  project = var.project
  region  = var.region
}
