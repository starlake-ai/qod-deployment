locals {
  cloudwatch = var.telemetry_destination == "cloudwatch"
  log_group  = "/qod/${local.name}"
  # The groups the collector writes to (module contract): created here with a
  # retention, so destroy removes them and the collector needs no
  # logs:CreateLogGroup.
  log_groups = local.cloudwatch ? toset([local.log_group, "${local.log_group}/metrics"]) : toset([])
}

resource "aws_cloudwatch_log_group" "qod" {
  for_each = local.log_groups

  name              = each.value
  retention_in_days = var.cloudwatch_retention_days
}

# The collector's identity (telemetry namespace, its own service account):
# CloudWatch Logs only. EMF metrics are log events, so no
# cloudwatch:PutMetricData.
resource "aws_iam_role" "collector" {
  count = local.cloudwatch ? 1 : 0

  name               = "${local.name}-qod-collector"
  assume_role_policy = local.pod_identity_trust["collector"]
}

resource "aws_iam_role_policy" "collector" {
  count = local.cloudwatch ? 1 : 0

  name = "${local.name}-qod-cloudwatch"
  role = aws_iam_role.collector[0].id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["logs:CreateLogStream", "logs:PutLogEvents", "logs:DescribeLogStreams"]
        Resource = flatten([for g in aws_cloudwatch_log_group.qod : [g.arn, "${g.arn}:*"]])
      },
      {
        Effect   = "Allow"
        Action   = ["logs:DescribeLogGroups"]
        Resource = ["*"]
      },
    ]
  })
}

resource "aws_eks_pod_identity_association" "collector" {
  count = local.cloudwatch ? 1 : 0

  cluster_name    = aws_eks_cluster.this.name
  namespace       = module.qod.collector_service_account.namespace
  service_account = module.qod.collector_service_account.name
  role_arn        = aws_iam_role.collector[0].arn
}
