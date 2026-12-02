terraform {
  required_version = ">= 1.12"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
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

provider "aws" {
  region  = var.region
  profile = var.aws_profile != "" ? var.aws_profile : null

  default_tags {
    tags = merge(
      {
        Project   = "quack-on-demand"
        ManagedBy = "terraform"
        Stack     = "aws-kubernetes"
      },
      var.extra_tags,
    )
  }

  # network.tf tags the network module's subnets with aws_ec2_tag
  # (kubernetes.io/role/elb, kubernetes.io/cluster/<name>). Without this,
  # aws_subnet would strip those tags on the next apply and aws_ec2_tag would
  # add them back on the one after: a diff on every plan. aws_ec2_tag does not
  # honour ignore_tags, so it still owns them. EKS and the cloud provider also
  # tag their own resources under kubernetes.io/.
  ignore_tags {
    key_prefixes = ["kubernetes.io/"]
  }
}

# The kubernetes and helm providers reach the cluster this stack creates. The
# token comes from `aws eks get-token` at each call (exec), not from an
# aws_eks_cluster_auth data source: that token is minted at plan time and
# expires after 15 minutes, before a first apply (cluster, node groups, RDS,
# then the Helm releases) is done. Needs the aws CLI on PATH. Mocked in tests.
locals {
  eks_token_args = concat(
    ["eks", "get-token", "--cluster-name", aws_eks_cluster.this.name, "--region", var.region, "--output", "json"],
    var.aws_profile != "" ? ["--profile", var.aws_profile] : [],
  )
}

provider "kubernetes" {
  host                   = aws_eks_cluster.this.endpoint
  cluster_ca_certificate = base64decode(aws_eks_cluster.this.certificate_authority[0].data)

  exec {
    api_version = "client.authentication.k8s.io/v1beta1"
    command     = "aws"
    args        = local.eks_token_args
  }
}

provider "helm" {
  kubernetes = {
    host                   = aws_eks_cluster.this.endpoint
    cluster_ca_certificate = base64decode(aws_eks_cluster.this.certificate_authority[0].data)
    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = local.eks_token_args
    }
  }
}
