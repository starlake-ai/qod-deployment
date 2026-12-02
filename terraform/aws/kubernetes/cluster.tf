locals {
  name = var.name_prefix

  # What in-cluster clients (the managers' Kubernetes client) dial: the first
  # host of the Service CIDR, fixed before the cluster exists.
  api_cluster_ip = cidrhost(var.service_cidr, 1)

  # The service account each Pod Identity role serves. QoD's and the
  # collector's are the module's service_account and collector_service_account
  # outputs (the associations use those; a test checks they match), written
  # from the same inputs here: the roles feed the module's depends_on, so
  # reading its outputs in their trust policies is a cycle. The collector's
  # exists with cloudwatch only.
  pod_identity_subjects = merge(
    {
      ebs_csi = { namespace = "kube-system", name = "ebs-csi-controller-sa" }
      qod     = { namespace = var.namespace, name = "qod-quack-on-demand" }
    },
    local.cloudwatch ? { collector = { namespace = "${var.namespace}-telemetry", name = "qod-otel-opentelemetry-collector" } } : {},
  )

  # Trust policy of each Pod Identity role: the EKS Pod Identity service, for
  # this cluster only, and for its own service account only. EKS Pod Identity
  # sets the kubernetes-namespace and kubernetes-service-account session tags
  # on the role session, so an association of the role with any other service
  # account fails to assume it.
  pod_identity_trust = {
    for k, s in local.pod_identity_subjects : k => jsonencode({
      Version = "2012-10-17"
      Statement = [{
        Effect    = "Allow"
        Principal = { Service = "pods.eks.amazonaws.com" }
        Action    = ["sts:AssumeRole", "sts:TagSession"]
        Condition = {
          StringEquals = {
            "aws:SourceAccount"                         = data.aws_caller_identity.current.account_id
            "aws:RequestTag/kubernetes-namespace"       = s.namespace
            "aws:RequestTag/kubernetes-service-account" = s.name
          }
          ArnEquals = { "aws:SourceArn" = aws_eks_cluster.this.arn }
        }
      }]
    })
  }
}

data "aws_partition" "current" {}
data "aws_caller_identity" "current" {}

# The caller as an IAM principal: an assumed-role session ARN
# (arn:aws:sts::...:assumed-role/R/s) becomes its role ARN, which is what an
# access entry takes.
data "aws_iam_session_context" "current" {
  arn = data.aws_caller_identity.current.arn
}

# --- Control plane -------------------------------------------------------------

resource "aws_iam_role" "cluster" {
  name = "${local.name}-eks-cluster"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
    }]
  })
}

resource "aws_iam_role_policy_attachment" "cluster" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonEKSClusterPolicy"
}

resource "aws_eks_cluster" "this" {
  name     = local.name
  version  = var.kubernetes_version
  role_arn = aws_iam_role.cluster.arn

  # Access entries only (no aws-auth ConfigMap). The creator gets no implicit
  # admin: aws_eks_access_entry.admin below names it, so Terraform owns it.
  access_config {
    authentication_mode                         = "API"
    bootstrap_cluster_creator_admin_permissions = false
  }

  # The kubernetes Service ClusterIP is cidrhost(service_cidr, 1): set here so
  # the managers' API egress rule is known at plan time.
  kubernetes_network_config {
    service_ipv4_cidr = var.service_cidr
  }

  # Private endpoint for the nodes; public endpoint for Terraform and kubectl,
  # from operator_cidr only.
  vpc_config {
    subnet_ids              = module.network.private_subnet_ids
    endpoint_private_access = true
    endpoint_public_access  = true
    public_access_cidrs     = [var.operator_cidr]
  }

  depends_on = [aws_iam_role_policy_attachment.cluster, terraform_data.inputs]
}

# --- Cluster admins ---------------------------------------------------------------

locals {
  admin_arns = toset(concat([data.aws_iam_session_context.current.issuer_arn], var.cluster_admin_arns))
}

resource "aws_eks_access_entry" "admin" {
  for_each = local.admin_arns

  cluster_name  = aws_eks_cluster.this.name
  principal_arn = each.value
  type          = "STANDARD"
}

resource "aws_eks_access_policy_association" "admin" {
  for_each = local.admin_arns

  cluster_name  = aws_eks_cluster.this.name
  principal_arn = aws_eks_access_entry.admin[each.key].principal_arn
  policy_arn    = "arn:${data.aws_partition.current.partition}:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"

  access_scope {
    type = "cluster"
  }
}

# --- Add-ons -------------------------------------------------------------------------
# Versions: EKS's default for the cluster's Kubernetes version. The VPC CNI,
# kube-proxy and the Pod Identity agent are DaemonSets and go before the nodes
# (a node joins with its CNI configured); CoreDNS and the EBS CSI controller
# are Deployments and need nodes.

resource "aws_eks_addon" "vpc_cni" {
  cluster_name                = aws_eks_cluster.this.name
  addon_name                  = "vpc-cni"
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"
  # The network policy agent enforces the chart's and the module's
  # NetworkPolicies (eBPF, before kube-proxy's DNAT).
  configuration_values = jsonencode({ enableNetworkPolicy = "true" })
}

resource "aws_eks_addon" "kube_proxy" {
  cluster_name                = aws_eks_cluster.this.name
  addon_name                  = "kube-proxy"
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"
}

resource "aws_eks_addon" "pod_identity_agent" {
  cluster_name                = aws_eks_cluster.this.name
  addon_name                  = "eks-pod-identity-agent"
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"
  # Query pods get their S3 credentials from the agent on their own node:
  # it must run on the tainted query nodes too.
  configuration_values = jsonencode({ tolerations = [{ operator = "Exists" }] })
}

resource "aws_eks_addon" "coredns" {
  cluster_name                = aws_eks_cluster.this.name
  addon_name                  = "coredns"
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  depends_on = [aws_eks_node_group.system]
}

resource "aws_iam_role" "ebs_csi" {
  name               = "${local.name}-ebs-csi"
  assume_role_policy = local.pod_identity_trust["ebs_csi"]
}

resource "aws_iam_role_policy_attachment" "ebs_csi" {
  role       = aws_iam_role.ebs_csi.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}

resource "aws_eks_addon" "ebs_csi" {
  cluster_name                = aws_eks_cluster.this.name
  addon_name                  = "aws-ebs-csi-driver"
  resolve_conflicts_on_create = "OVERWRITE"
  resolve_conflicts_on_update = "OVERWRITE"

  pod_identity_association {
    role_arn        = aws_iam_role.ebs_csi.arn
    service_account = local.pod_identity_subjects.ebs_csi.name
  }

  depends_on = [aws_eks_node_group.system, aws_eks_addon.pod_identity_agent, aws_iam_role_policy_attachment.ebs_csi]
}
