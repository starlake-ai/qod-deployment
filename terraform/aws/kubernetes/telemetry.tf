locals {
  cloudwatch = var.telemetry_destination == "cloudwatch"
  log_group  = "/qod/${local.name}"
  # The groups the collector writes to (module contract): created here with a
  # retention, so destroy removes them and the collector needs no
  # logs:CreateLogGroup.
  log_groups = local.cloudwatch ? toset([local.log_group, "${local.log_group}/metrics"]) : toset([])
  # Their ARNs, from the names (known at plan time): the groups themselves
  # exist before the collector starts (module.qod depends on them).
  log_group_arns = [
    for g in sort(local.log_groups) :
    "arn:${data.aws_partition.current.partition}:logs:${var.region}:${data.aws_caller_identity.current.account_id}:log-group:${g}"
  ]
}

resource "aws_cloudwatch_log_group" "qod" {
  for_each = local.log_groups

  name              = each.value
  retention_in_days = var.cloudwatch_retention_days
}

# The collector's identity (telemetry namespace, its own service account):
# CloudWatch Logs only. EMF metrics are log events, so no
# cloudwatch:PutMetricData. The exporters (awscloudwatchlogs, awsemf, through
# internal/aws/cwlogs in collector-contrib 0.166.0) call CreateLogStream and
# PutLogEvents, and CreateLogGroup or PutRetentionPolicy only for a missing
# group or a retention setting; they call no Describe API. The groups exist
# and the module sets no retention, so the two write actions are all they
# need: on the two groups (CreateLogStream) and their streams (PutLogEvents).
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
    Statement = [{
      Effect   = "Allow"
      Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
      Resource = flatten([for a in local.log_group_arns : [a, "${a}:*"]])
    }]
  })
}

resource "aws_eks_pod_identity_association" "collector" {
  count = local.cloudwatch ? 1 : 0

  cluster_name    = aws_eks_cluster.this.name
  namespace       = module.qod.collector_service_account.namespace
  service_account = module.qod.collector_service_account.name
  role_arn        = aws_iam_role.collector[0].arn
}
