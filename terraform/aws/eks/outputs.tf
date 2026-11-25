output "cluster_name" {
  description = "EKS cluster name"
  value       = module.eks.cluster_name
}

output "namespace" {
  description = "Kubernetes namespace the release is installed into"
  value       = module.qod_release.namespace
}

output "kubeconfig_command" {
  description = "Run this to point kubectl at the new cluster"
  value       = "aws eks update-kubeconfig --name ${module.eks.cluster_name} --region ${var.region}"
}

output "rest_ui_service" {
  description = "Get the REST/UI NLB hostname with: kubectl -n <ns> get svc quack-on-demand"
  value       = "kubectl -n ${module.qod_release.namespace} get svc quack-on-demand -o jsonpath='{.status.loadBalancer.ingress[0].hostname}'"
}

output "flightsql_service" {
  description = "Get the FlightSQL NLB hostname with: kubectl -n <ns> get svc quack-on-demand-flightsql"
  value       = "kubectl -n ${module.qod_release.namespace} get svc quack-on-demand-flightsql -o jsonpath='{.status.loadBalancer.ingress[0].hostname}'"
}

output "rds_host" {
  description = "RDS PostgreSQL endpoint host (private)"
  value       = module.rds.host
}

output "ducklake_bucket" {
  description = "S3 bucket holding DuckLake parquet data"
  value       = module.s3.bucket
}

output "admin_password" {
  value     = local.admin_password
  sensitive = true
}

output "api_key" {
  value     = random_password.api_key.result
  sensitive = true
}

output "s3_logs_bucket" {
  value = module.s3.logs_bucket
}
