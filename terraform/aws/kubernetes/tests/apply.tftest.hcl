# Mocked apply, then destroy at teardown: proves the apply and destroy graphs
# have no cycle. The Pod Identity associations are built from the module's
# service account outputs, and their ARNs go back into the module as service
# account annotations (Decision 5); a plan run alone does not build the apply
# or destroy graph. The mocks give the ids and ARNs the provider validates.

mock_provider "aws" {
  mock_data "aws_availability_zones" {
    defaults = { names = ["eu-west-3a", "eu-west-3b", "eu-west-3c"] }
  }
  mock_data "aws_availability_zone" {
    defaults = { zone_id = "euw3-az1" }
  }
  mock_data "aws_region" {
    defaults = { name = "eu-west-3" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012", arn = "arn:aws:sts::123456789012:assumed-role/admin/session" }
  }
  mock_data "aws_iam_session_context" {
    defaults = { issuer_arn = "arn:aws:iam::123456789012:role/admin" }
  }

  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::123456789012:role/mock" }
  }
  mock_resource "aws_vpc" {
    defaults = { id = "vpc-0123456789abcdef0" }
  }
  mock_resource "aws_subnet" {
    defaults = { id = "subnet-0123456789abcdef0", availability_zone = "eu-west-3a" }
  }
  mock_resource "aws_security_group" {
    defaults = { id = "sg-0123456789abcdef0" }
  }
  mock_resource "aws_launch_template" {
    defaults = { id = "lt-0123456789abcdef0", latest_version = 1 }
  }
  mock_resource "aws_eks_cluster" {
    defaults = {
      arn                   = "arn:aws:eks:eu-west-3:123456789012:cluster/qod"
      endpoint              = "https://0123456789ABCDEF.gr7.eu-west-3.eks.amazonaws.com"
      certificate_authority = [{ data = "bW9jaw==" }]
    }
  }
  mock_resource "aws_eks_pod_identity_association" {
    defaults = { association_arn = "arn:aws:eks:eu-west-3:123456789012:podidentityassociation/qod/a-0123456789abcdef0" }
  }
  mock_resource "aws_s3_bucket" {
    defaults = { arn = "arn:aws:s3:::qod-ducklake-0a1b2c3d", bucket = "qod-ducklake-0a1b2c3d" }
  }
  mock_resource "aws_s3_directory_bucket" {
    defaults = { arn = "arn:aws:s3express:eu-west-3:123456789012:bucket/qod-ducklake-0a1b2c3d--euw3-az1--x-s3", bucket = "qod-ducklake-0a1b2c3d--euw3-az1--x-s3" }
  }
  mock_resource "aws_cloudwatch_log_group" {
    defaults = { arn = "arn:aws:logs:eu-west-3:123456789012:log-group:/qod/qod" }
  }
  mock_resource "aws_db_instance" {
    defaults = { address = "qod-pg.example.eu-west-3.rds.amazonaws.com", port = 5432, username = "qodadmin" }
  }
}

mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "random" {}
mock_provider "tls" {}

variables {
  operator_cidr = "203.0.113.4/32"
}

# Defaults: standard bucket, cloudwatch (both associations annotated).
run "apply_defaults" {
  command = apply

  assert {
    condition     = length(aws_eks_pod_identity_association.collector) == 1
    error_message = "cloudwatch: the collector has its association"
  }
}

# S3 Express, no telemetry (no collector association).
run "apply_high_performance_without_telemetry" {
  command = apply

  variables {
    object_storage_tier   = "high_performance"
    telemetry_destination = "none"
  }

  assert {
    condition     = length(aws_s3_directory_bucket.ducklake) == 1 && length(aws_eks_pod_identity_association.collector) == 0
    error_message = "high_performance without telemetry: a directory bucket, no collector association"
  }

  assert {
    condition     = length(module.network.private_route_table_ids) == 1 && aws_vpc_endpoint.s3express[0].route_table_ids == toset(module.network.private_route_table_ids)
    error_message = "the S3 Express endpoint is on the network module's private route table, not on a lookup that runs before the subnet association exists"
  }
}

# in_cluster telemetry with both load balancers.
run "apply_in_cluster_with_load_balancers" {
  command = apply

  variables {
    telemetry_destination   = "in_cluster"
    flightsql_allowed_cidrs = ["198.51.100.0/24"]
    rest_ui_public          = true
  }

  assert {
    condition     = module.qod.grafana_command != null
    error_message = "in_cluster: Grafana in the cluster"
  }
}
