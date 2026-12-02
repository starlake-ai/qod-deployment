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
    condition     = aws_eks_node_group.system.version == "1.35" && aws_eks_node_group.query.version == "1.35"
    error_message = "both node groups follow the control plane's version"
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

override_resource {
  target          = random_id.bucket_suffix
  override_during = plan
  values          = { hex = "0a1b2c3d" }
}

override_resource {
  target          = aws_s3_bucket.ducklake
  override_during = plan
  values          = { arn = "arn:aws:s3:::qod-ducklake-0a1b2c3d", bucket = "qod-ducklake-0a1b2c3d" }
}

override_resource {
  target          = aws_s3_directory_bucket.ducklake
  override_during = plan
  values          = { arn = "arn:aws:s3express:eu-west-3:123456789012:bucket/qod-ducklake-0a1b2c3d--euw3-az1--x-s3", bucket = "qod-ducklake-0a1b2c3d--euw3-az1--x-s3" }
}

run "catalog" {
  command = plan

  assert {
    condition     = one(aws_security_group.rds.ingress).from_port == 5432 && one(aws_security_group.rds.ingress).to_port == 5432 && try(length(one(aws_security_group.rds.ingress).cidr_blocks), 0) == 0
    error_message = "RDS admits 5432 from the cluster security group only"
  }
}

run "standard_storage" {
  command = plan

  assert {
    condition     = length(aws_s3_bucket.ducklake) == 1 && length(aws_s3_directory_bucket.ducklake) == 0 && length(aws_vpc_endpoint.s3express) == 0
    error_message = "standard: one general purpose bucket"
  }

  assert {
    condition     = local.data_path == "s3://qod-ducklake-0a1b2c3d/qod" && local.s3.endpoint == "https://s3.eu-west-3.amazonaws.com" && local.s3.url_style == "vhost" && local.s3.region == "eu-west-3"
    error_message = "QoD writes to the bucket through the regional endpoint"
  }

  assert {
    condition     = aws_s3_bucket.ducklake[0].force_destroy == false
    error_message = "destroy keeps a bucket that holds data by default"
  }
}

run "high_performance_storage" {
  command = plan

  variables {
    object_storage_tier = "high_performance"
  }

  assert {
    condition     = length(aws_s3_bucket.ducklake) == 0 && aws_s3_directory_bucket.ducklake[0].location[0].name == "euw3-az1" && aws_s3_directory_bucket.ducklake[0].location[0].type == "AvailabilityZone"
    error_message = "high_performance: a directory bucket in the first private subnet's AZ"
  }

  assert {
    condition     = endswith(aws_s3_directory_bucket.ducklake[0].bucket, "--euw3-az1--x-s3")
    error_message = "directory bucket names end in --<az-id>--x-s3"
  }

  assert {
    condition     = local.s3.endpoint == "https://s3express-euw3-az1.eu-west-3.amazonaws.com" && local.s3.url_style == "vhost"
    error_message = "the zonal endpoint, virtual-host style"
  }

  assert {
    condition     = local.data_path == "s3://qod-ducklake-0a1b2c3d--euw3-az1--x-s3/qod/"
    error_message = "the DATA_PATH ends in /"
  }

  assert {
    condition     = length(local.query_subnet_ids) == 1
    error_message = "the query nodes are pinned to the bucket's subnet"
  }

  assert {
    condition     = aws_vpc_endpoint.s3express[0].service_name == "com.amazonaws.eu-west-3.s3express" && aws_vpc_endpoint.s3express[0].vpc_endpoint_type == "Gateway"
    error_message = "zonal traffic goes through the S3 Express gateway endpoint"
  }
}

run "module_inputs" {
  command = plan

  assert {
    condition     = local.kube_api.cidrs == ["172.20.0.1/32"] && local.kube_api.ports == [443]
    error_message = "the managers reach the API through the kubernetes ClusterIP on 443 only"
  }

  assert {
    condition     = length(local.extra_egress) == 1 && local.extra_egress[0].port == 80 && local.extra_egress[0].cidrs == ["169.254.170.23/32"]
    error_message = "query pods reach the Pod Identity agent, and nothing else on 80"
  }

  assert {
    condition     = local.postgres.cidr == "10.42.0.0/16" && local.postgres.database == "qod"
    error_message = "PostgreSQL egress narrowed to the VPC"
  }

  assert {
    condition     = var.lb_annotations["service.beta.kubernetes.io/aws-load-balancer-type"] == "nlb" && length(var.lb_annotations) == 1
    error_message = "NLB by default: the Classic LB hides the client IP"
  }

  assert {
    condition     = aws_eks_pod_identity_association.qod.namespace == "qod" && aws_eks_pod_identity_association.qod.service_account == "qod-quack-on-demand"
    error_message = "QoD's Pod Identity is bound to the module's service account"
  }
}

run "standard_identity" {
  command = plan

  assert {
    condition = jsondecode(aws_iam_role_policy.qod.policy).Statement == [
      { Effect = "Allow", Action = ["s3:ListBucket", "s3:GetBucketLocation"], Resource = ["arn:aws:s3:::qod-ducklake-0a1b2c3d"] },
      { Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload"], Resource = ["arn:aws:s3:::qod-ducklake-0a1b2c3d/*"] },
    ]
    error_message = "the QoD role reaches the DuckLake bucket only"
  }

  assert {
    condition     = jsondecode(aws_iam_role.qod.assume_role_policy).Statement[0].Condition.StringEquals["aws:SourceAccount"] == "123456789012"
    error_message = "the QoD role trusts EKS Pod Identity in this account"
  }

  assert {
    condition = alltrue([
      for role, sa in {
        (aws_iam_role.qod.assume_role_policy)          = ["qod", "qod-quack-on-demand"]
        (aws_iam_role.collector[0].assume_role_policy) = ["qod-telemetry", "qod-otel-opentelemetry-collector"]
        (aws_iam_role.ebs_csi.assume_role_policy)      = ["kube-system", "ebs-csi-controller-sa"]
      } :
      jsondecode(role).Statement[0].Condition.StringEquals["aws:RequestTag/kubernetes-namespace"] == sa[0] &&
      jsondecode(role).Statement[0].Condition.StringEquals["aws:RequestTag/kubernetes-service-account"] == sa[1]
    ])
    error_message = "each Pod Identity role trusts its own namespace and service account only"
  }

  assert {
    condition     = local.pod_identity_subjects.qod == module.qod.service_account && local.pod_identity_subjects.collector == module.qod.collector_service_account
    error_message = "the trust policies name the module's service accounts"
  }
}

run "pod_identity_in_another_namespace" {
  command = plan

  variables {
    namespace = "lake"
  }

  assert {
    condition = (
      local.pod_identity_subjects.qod == module.qod.service_account &&
      local.pod_identity_subjects.collector == module.qod.collector_service_account &&
      jsondecode(aws_iam_role.collector[0].assume_role_policy).Statement[0].Condition.StringEquals["aws:RequestTag/kubernetes-namespace"] == "lake-telemetry"
    )
    error_message = "the trust policies follow the module's service accounts in any namespace"
  }
}

run "high_performance_identity" {
  command = plan

  variables {
    object_storage_tier = "high_performance"
  }

  assert {
    condition = jsondecode(aws_iam_role_policy.qod.policy).Statement == [
      { Effect = "Allow", Action = ["s3express:CreateSession"], Resource = ["arn:aws:s3express:eu-west-3:123456789012:bucket/qod-ducklake-0a1b2c3d--euw3-az1--x-s3"] },
    ]
    error_message = "the QoD role may open sessions on the directory bucket only"
  }
}

run "cloudwatch_telemetry_by_default" {
  command = plan

  assert {
    condition     = local.telemetry_cloudwatch.region == "eu-west-3" && local.telemetry_cloudwatch.log_group == "/qod/qod" && local.telemetry_cloudwatch.metrics_namespace == "QoD"
    error_message = "cloudwatch is the default destination"
  }

  assert {
    condition     = length(aws_cloudwatch_log_group.qod) == 2 && alltrue([for g in aws_cloudwatch_log_group.qod : g.retention_in_days == 30])
    error_message = "the stack owns the log groups, with a retention"
  }

  assert {
    condition     = aws_eks_pod_identity_association.collector[0].namespace == "qod-telemetry" && aws_eks_pod_identity_association.collector[0].service_account == "qod-otel-opentelemetry-collector"
    error_message = "the collector's Pod Identity is bound to the module's collector service account"
  }

  assert {
    condition     = !contains(flatten([for s in jsondecode(aws_iam_role_policy.collector[0].policy).Statement : s.Action]), "logs:CreateLogGroup") && contains(flatten([for s in jsondecode(aws_iam_role_policy.collector[0].policy).Statement : s.Action]), "logs:PutLogEvents")
    error_message = "the collector writes to the stack's log groups and creates none"
  }

  assert {
    condition = jsondecode(aws_iam_role_policy.collector[0].policy).Statement == [{
      Effect = "Allow"
      Action = ["logs:CreateLogStream", "logs:PutLogEvents"]
      Resource = [
        "arn:aws:logs:eu-west-3:123456789012:log-group:/qod/qod",
        "arn:aws:logs:eu-west-3:123456789012:log-group:/qod/qod:*",
        "arn:aws:logs:eu-west-3:123456789012:log-group:/qod/qod/metrics",
        "arn:aws:logs:eu-west-3:123456789012:log-group:/qod/qod/metrics:*",
      ]
    }]
    error_message = "the collector's only grant: the two write actions on the two log groups and their streams"
  }
}

run "no_telemetry" {
  command = plan

  variables {
    telemetry_destination = "none"
  }

  assert {
    condition     = length(aws_cloudwatch_log_group.qod) == 0 && length(aws_iam_role.collector) == 0 && length(aws_eks_pod_identity_association.collector) == 0 && local.telemetry_cloudwatch == null
    error_message = "none: no CloudWatch resources"
  }
}

run "in_cluster_telemetry" {
  command = plan

  variables {
    telemetry_destination = "in_cluster"
  }

  assert {
    condition     = local.telemetry_cloudwatch == null && length(aws_iam_role.collector) == 0 && module.qod.grafana_command != null
    error_message = "in_cluster: Grafana in the cluster, no CloudWatch identity"
  }
}

run "outputs" {
  command = plan

  assert {
    condition = yamldecode(output.query_pool_placement) == {
      nodeSelector = { "qod.starlake.ai/pool" = "query" }
      tolerations  = [{ key = "qod.starlake.ai/query", operator = "Equal", value = "true", effect = "NoSchedule" }]
    }
    error_message = "query_pool_placement matches the query group's label and taint"
  }

  assert {
    condition     = output.kubeconfig_command == "aws eks update-kubeconfig --region eu-west-3 --name qod --kubeconfig ./qod.kubeconfig"
    error_message = "the kubeconfig command writes a dedicated file, never ~/.kube/config"
  }

  assert {
    condition     = output.postgres_password_command == "kubectl -n qod get secret qod-postgres -o jsonpath='{.data.password}' | base64 -d"
    error_message = "the RDS password is read from its Secret, never output"
  }

  assert {
    condition     = output.data_path == local.data_path && output.s3_endpoint == local.s3.endpoint && output.bucket == "qod-ducklake-0a1b2c3d"
    error_message = "the storage outputs"
  }

  assert {
    condition     = strcontains(output.telemetry_console_url.logs, "log-group/$252Fqod$252Fqod") && strcontains(output.telemetry_console_url.metrics, "namespace=~'QoD")
    error_message = "the console URLs open the QoD log group and metrics namespace"
  }
}

run "outputs_without_cloudwatch" {
  command = plan

  variables {
    telemetry_destination = "none"
  }

  assert {
    condition     = output.telemetry_console_url == null
    error_message = "no console URL without CloudWatch"
  }
}
