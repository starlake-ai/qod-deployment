locals {
  # Query nodes: QoD pools reach them through query_pool_placement.
  query_label = { "qod.starlake.ai/pool" = "query" }
  query_taint = { key = "qod.starlake.ai/query", value = "true" }
  # A pool cohort placement that lands on them (query_pool_placement output;
  # the smoke test creates its pool with it).
  query_placement = {
    nodeSelector = local.query_label
    tolerations  = [{ key = local.query_taint.key, operator = "Equal", value = local.query_taint.value, effect = "NoSchedule" }]
  }

  # high_performance: the query nodes sit in the directory bucket's AZ.
  query_subnet_ids = var.object_storage_tier == "high_performance" ? [module.network.private_subnet_ids[var.express_subnet_index]] : module.network.private_subnet_ids

  # nodeadm NodeConfig: RAID0 over every instance-store NVMe disk, mounted at
  # /mnt/k8s-disks/0, with /var/lib/kubelet, /var/lib/containerd and
  # /var/log/pods bind-mounted onto it, before kubelet starts. EKS merges this
  # MIME part with its own (the launch template has no AMI), so no cluster
  # section is needed.
  query_user_data = <<-EOT
    MIME-Version: 1.0
    Content-Type: multipart/mixed; boundary="QOD"

    --QOD
    Content-Type: application/node.eks.aws

    apiVersion: node.eks.aws/v1alpha1
    kind: NodeConfig
    spec:
      instance:
        localStorage:
          strategy: RAID0

    --QOD--
  EOT
}

resource "aws_iam_role" "node" {
  name = "${local.name}-eks-node"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

# AmazonEKSWorkerNodePolicy also carries eks-auth:AssumeRoleForPodIdentity,
# which the Pod Identity agent uses.
resource "aws_iam_role_policy_attachment" "node" {
  for_each = toset([
    "AmazonEKSWorkerNodePolicy",
    "AmazonEKS_CNI_Policy",
    "AmazonEC2ContainerRegistryReadOnly",
  ])
  role       = aws_iam_role.node.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/${each.value}"
}

# Both launch templates: encrypted gp3 root, IMDSv2 only, and a hop limit of 1
# so no pod (QoD query pods run user SQL) reaches the node's credentials. The
# pods that need AWS use Pod Identity; aws-node and the agent run on the host
# network. No subnet, instance profile or AMI here: managed node groups set them.
resource "aws_launch_template" "system" {
  name_prefix = "${local.name}-system-"

  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_size           = var.node_root_volume_gb
      volume_type           = "gp3"
      encrypted             = true
      delete_on_termination = true
    }
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  tag_specifications {
    resource_type = "instance"
    tags          = { Name = "${local.name}-system" }
  }
}

resource "aws_launch_template" "query" {
  name_prefix = "${local.name}-query-"

  block_device_mappings {
    device_name = "/dev/xvda"
    ebs {
      volume_size           = var.node_root_volume_gb
      volume_type           = "gp3"
      encrypted             = true
      delete_on_termination = true
    }
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  user_data = base64encode(local.query_user_data)

  tag_specifications {
    resource_type = "instance"
    tags          = { Name = "${local.name}-query" }
  }
}

# Managers, CoreDNS, the EBS CSI controller (and Prometheus, Loki, Grafana with
# in_cluster). Untainted.
resource "aws_eks_node_group" "system" {
  cluster_name    = aws_eks_cluster.this.name
  node_group_name = "${local.name}-system"
  # Follows the control plane: a kubernetes_version bump upgrades the nodes too.
  version        = aws_eks_cluster.this.version
  node_role_arn  = aws_iam_role.node.arn
  subnet_ids     = module.network.private_subnet_ids
  ami_type       = "AL2023_x86_64_STANDARD"
  instance_types = [var.system_instance_type]

  scaling_config {
    desired_size = var.system_node_count
    min_size     = var.system_node_count
    max_size     = var.system_node_count
  }

  launch_template {
    id      = aws_launch_template.system.id
    version = aws_launch_template.system.latest_version
  }

  depends_on = [
    aws_iam_role_policy_attachment.node,
    aws_eks_addon.vpc_cni,
    aws_eks_addon.kube_proxy,
    aws_eks_addon.pod_identity_agent,
  ]
}

# Query pods only: tainted, labelled, on instance-store NVMe.
resource "aws_eks_node_group" "query" {
  cluster_name    = aws_eks_cluster.this.name
  node_group_name = "${local.name}-query"
  # Follows the control plane: a kubernetes_version bump upgrades the nodes too.
  version        = aws_eks_cluster.this.version
  node_role_arn  = aws_iam_role.node.arn
  subnet_ids     = local.query_subnet_ids
  ami_type       = "AL2023_x86_64_STANDARD"
  instance_types = [var.query_instance_type]

  scaling_config {
    desired_size = var.query_node_count
    min_size     = var.query_node_count
    max_size     = var.query_node_count
  }

  launch_template {
    id      = aws_launch_template.query.id
    version = aws_launch_template.query.latest_version
  }

  labels = local.query_label

  taint {
    key    = local.query_taint.key
    value  = local.query_taint.value
    effect = "NO_SCHEDULE"
  }

  depends_on = [
    aws_iam_role_policy_attachment.node,
    aws_eks_addon.vpc_cni,
    aws_eks_addon.kube_proxy,
    aws_eks_addon.pod_identity_agent,
  ]
}
