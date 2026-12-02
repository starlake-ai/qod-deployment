output "cluster_name" {
  value = aws_eks_cluster.this.name
}

output "kubeconfig_command" {
  description = "Writes a kubeconfig for this cluster to its own file (never ~/.kube/config); then export KUBECONFIG=$PWD/<cluster>.kubeconfig."
  value       = "aws eks update-kubeconfig --region ${var.region} --name ${aws_eks_cluster.this.name} --kubeconfig ./${aws_eks_cluster.this.name}.kubeconfig${var.aws_profile != "" ? " --profile ${var.aws_profile}" : ""}"
}

output "namespace" {
  value = module.qod.namespace
}

output "lb_address" {
  description = "NLB hostname of Flight SQL (31338) and Quack (9494). Null until flightsql_allowed_cidrs is set. A new NLB takes 1 to 2 minutes to resolve and pass its health checks."
  value       = module.qod.lb_address
}

output "admin_ui_command" {
  value = module.qod.admin_ui_command
}

output "admin_password_command" {
  value = module.qod.admin_password_command
}

output "tls_cert_pem" {
  value = module.qod.tls_cert_pem
}

output "telemetry_console_url" {
  description = "cloudwatch: the CloudWatch console on the QoD log group and metrics namespace."
  value = local.cloudwatch ? {
    logs    = "https://${var.region}.console.aws.amazon.com/cloudwatch/home?region=${var.region}#logsV2:log-groups/log-group/${replace(local.log_group, "/", "$252F")}"
    metrics = "https://${var.region}.console.aws.amazon.com/cloudwatch/home?region=${var.region}#metricsV2?graph=~()&namespace=~'${var.cloudwatch_metrics_namespace}"
  } : null
}

output "grafana_command" {
  value = module.qod.grafana_command
}

output "grafana_password_command" {
  value = module.qod.grafana_password_command
}

output "postgres_host" {
  value = module.rds.host
}

output "postgres_password_command" {
  description = "Prints the RDS master password, from the Secret the module stores it in."
  value       = "kubectl -n ${module.qod.namespace} get secret qod-postgres -o jsonpath='{.data.password}' | base64 -d"
}

output "bucket" {
  value = local.bucket
}

output "s3_endpoint" {
  value = local.s3.endpoint
}

output "data_path" {
  value = local.data_path
}

output "query_pool_placement" {
  description = "Paste under a pool's cohorts[].placement in the topology manifest (qod manifest export / import) to run its query pods on the query node group."
  value = yamlencode({
    nodeSelector = local.query_label
    tolerations  = [{ key = local.query_taint.key, operator = "Equal", value = local.query_taint.value, effect = "NoSchedule" }]
  })
}

output "vpc_id" {
  value = module.network.vpc_id
}
