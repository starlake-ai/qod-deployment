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
}

mock_provider "kubernetes" {}
mock_provider "helm" {}
mock_provider "random" {}
mock_provider "tls" {}

variables {
  operator_cidr = "203.0.113.4/32"
}

# Computed values a mocked plan leaves unknown, made known so the ARNs in the
# IAM policies and the storage settings can be checked.
override_resource {
  target          = aws_eks_cluster.this
  override_during = plan
  values = {
    arn                   = "arn:aws:eks:eu-west-3:123456789012:cluster/qod"
    endpoint              = "https://0123456789ABCDEF.gr7.eu-west-3.eks.amazonaws.com"
    certificate_authority = [{ data = "bW9jaw==" }]
  }
}

run "cluster_defaults" {
  command = plan

  assert {
    condition     = aws_eks_cluster.this.version == "1.35" && aws_eks_cluster.this.name == "qod"
    error_message = "EKS 1.35 named after name_prefix by default"
  }

  assert {
    condition     = aws_eks_cluster.this.access_config[0].authentication_mode == "API" && aws_eks_cluster.this.access_config[0].bootstrap_cluster_creator_admin_permissions == false
    error_message = "access entries only; the creator's admin access is an explicit access entry"
  }

  assert {
    condition     = aws_eks_cluster.this.vpc_config[0].endpoint_private_access && aws_eks_cluster.this.vpc_config[0].endpoint_public_access && aws_eks_cluster.this.vpc_config[0].public_access_cidrs == toset(["203.0.113.4/32"])
    error_message = "API endpoint private plus public, the public one limited to operator_cidr"
  }

  assert {
    condition     = aws_eks_cluster.this.kubernetes_network_config[0].service_ipv4_cidr == "172.20.0.0/16" && local.api_cluster_ip == "172.20.0.1"
    error_message = "the Service CIDR is set, so the kubernetes ClusterIP is its first host"
  }

  assert {
    condition     = keys(aws_eks_access_entry.admin) == ["arn:aws:iam::123456789012:role/admin"] && aws_eks_access_policy_association.admin["arn:aws:iam::123456789012:role/admin"].policy_arn == "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
    error_message = "the caller (its role, not its session) is cluster admin"
  }

  assert {
    condition     = jsondecode(aws_eks_addon.vpc_cni.configuration_values).enableNetworkPolicy == "true"
    error_message = "the VPC CNI enforces NetworkPolicies"
  }

  assert {
    condition     = aws_eks_addon.kube_proxy.addon_name == "kube-proxy" && aws_eks_addon.coredns.addon_name == "coredns" && aws_eks_addon.pod_identity_agent.addon_name == "eks-pod-identity-agent"
    error_message = "kube-proxy, CoreDNS and the Pod Identity agent are managed add-ons"
  }

  assert {
    condition     = jsondecode(aws_eks_addon.pod_identity_agent.configuration_values).tolerations[0].operator == "Exists"
    error_message = "the Pod Identity agent runs on the tainted query nodes too"
  }

  assert {
    condition     = aws_eks_addon.ebs_csi.addon_name == "aws-ebs-csi-driver" && one(aws_eks_addon.ebs_csi.pod_identity_association).service_account == "ebs-csi-controller-sa"
    error_message = "the EBS CSI driver signs with Pod Identity"
  }

  assert {
    condition     = jsondecode(aws_iam_role.ebs_csi.assume_role_policy).Statement[0].Principal.Service == "pods.eks.amazonaws.com" && jsondecode(aws_iam_role.ebs_csi.assume_role_policy).Statement[0].Condition.ArnEquals["aws:SourceArn"] == "arn:aws:eks:eu-west-3:123456789012:cluster/qod"
    error_message = "Pod Identity roles trust EKS Pod Identity for this cluster only"
  }

  assert {
    condition     = kubernetes_storage_class_v1.gp3.storage_provisioner == "ebs.csi.aws.com" && kubernetes_storage_class_v1.gp3.parameters.type == "gp3" && kubernetes_storage_class_v1.gp3.metadata[0].annotations["storageclass.kubernetes.io/is-default-class"] == "true"
    error_message = "gp3 through the EBS CSI driver is the default storage class"
  }

  assert {
    condition     = length(aws_ec2_tag.subnet) == 8 && aws_ec2_tag.subnet["public-0-elb"].key == "kubernetes.io/role/elb" && aws_ec2_tag.subnet["private-1-internal-elb"].key == "kubernetes.io/role/internal-elb" && aws_ec2_tag.subnet["public-1-cluster"].key == "kubernetes.io/cluster/qod"
    error_message = "the four subnets carry the load balancer role and cluster tags"
  }
}

run "node_groups" {
  command = plan

  assert {
    condition     = aws_eks_node_group.system.ami_type == "AL2023_x86_64_STANDARD" && aws_eks_node_group.system.scaling_config[0].desired_size == 2 && length(aws_eks_node_group.system.taint) == 0
    error_message = "two untainted AL2023 system nodes"
  }

  assert {
    condition     = one(aws_eks_node_group.query.instance_types) == "r5d.2xlarge" && aws_eks_node_group.query.labels["qod.starlake.ai/pool"] == "query" && length(aws_eks_node_group.query.labels) == 1
    error_message = "query nodes on an instance-store type, labelled"
  }

  assert {
    condition     = one(aws_eks_node_group.query.taint).key == "qod.starlake.ai/query" && one(aws_eks_node_group.query.taint).value == "true" && one(aws_eks_node_group.query.taint).effect == "NO_SCHEDULE"
    error_message = "query nodes are tainted"
  }

  assert {
    condition     = strcontains(base64decode(aws_launch_template.query.user_data), "Content-Type: application/node.eks.aws") && yamldecode(split("\n\n", base64decode(aws_launch_template.query.user_data))[2]).spec.instance.localStorage.strategy == "RAID0"
    error_message = "the query launch template carries a nodeadm NodeConfig with localStorage RAID0"
  }

  assert {
    condition     = aws_launch_template.query.image_id == null && aws_launch_template.system.image_id == null
    error_message = "no AMI in the launch templates: EKS merges its own user data"
  }

  assert {
    condition     = aws_launch_template.query.metadata_options[0].http_tokens == "required" && aws_launch_template.query.metadata_options[0].http_put_response_hop_limit == 1 && aws_launch_template.system.metadata_options[0].http_put_response_hop_limit == 1
    error_message = "IMDSv2 with hop limit 1: pods never reach the node's credentials"
  }

  assert {
    condition     = length(local.query_subnet_ids) == 2
    error_message = "standard tier: query nodes in both private subnets"
  }
}

run "extra_admins" {
  command = plan

  variables {
    cluster_admin_arns = ["arn:aws:iam::123456789012:role/ops"]
  }

  assert {
    condition     = length(aws_eks_access_entry.admin) == 2 && length(aws_eks_access_policy_association.admin) == 2
    error_message = "cluster_admin_arns adds access entries"
  }
}

run "rejects_overlapping_service_cidr" {
  command = plan

  variables {
    service_cidr = "10.42.0.0/20"
  }

  expect_failures = [terraform_data.inputs]
}

run "rejects_a_service_cidr_holding_the_vpc" {
  command = plan

  variables {
    vpc_cidr     = "172.20.64.0/20"
    service_cidr = "172.20.0.0/16"
  }

  expect_failures = [terraform_data.inputs]
}

run "rejects_a_destination_of_another_cloud" {
  command = plan

  variables {
    telemetry_destination = "google_cloud"
  }

  expect_failures = [var.telemetry_destination]
}

run "rejects_a_third_private_subnet" {
  command = plan

  variables {
    express_subnet_index = 2
  }

  expect_failures = [var.express_subnet_index]
}

run "rejects_unknown_tier" {
  command = plan

  variables {
    object_storage_tier = "express"
  }

  expect_failures = [var.object_storage_tier]
}
