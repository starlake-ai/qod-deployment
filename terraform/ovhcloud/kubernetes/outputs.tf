output "cluster_id" {
  description = "MKS cluster id."
  value       = ovh_cloud_project_kube.this.id
}

output "kubeconfig_command" {
  description = "Writes the cluster's kubeconfig to ./kubeconfig (mode 600) from the Terraform state, run in this directory (needs jq). Then: export KUBECONFIG=$PWD/kubeconfig."
  value       = "(umask 077; terraform show -json | jq -r '.values.root_module.resources[] | select(.address == \"ovh_cloud_project_kube.this\") | .values.kubeconfig' > kubeconfig)"
}

output "namespace" {
  value = module.qod.namespace
}

output "lb_address" {
  description = "Flight SQL (31338) and Quack (9494) address. Null until flightsql_allowed_cidrs is set."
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

output "telemetry_namespace" {
  value = module.qod.telemetry_namespace
}

output "grafana_command" {
  value = module.qod.grafana_command
}

output "grafana_password_command" {
  value = module.qod.grafana_password_command
}

output "postgres_host" {
  description = "Private host name of the catalog; it resolves to an address in nodes_subnet_cidr."
  value       = module.postgres.host
}

output "postgres_port" {
  value = module.postgres.port
}

output "bucket" {
  value = module.s3.bucket
}

output "s3_endpoint" {
  value = local.s3.endpoint
}

output "data_path" {
  value = local.data_path
}

output "nodes_subnet_cidr" {
  value = var.network_cidr
}

output "gateway_egress_ip" {
  description = "Public IP of the subnet's gateway. Standard-plan nodes reach the internet from it; Free-plan nodes use their own public IPs."
  value       = module.network.gateway_external_ip
}

output "query_pool_placement" {
  description = "Paste under a pool's cohorts[].placement in the topology manifest (qod manifest export / import) to run its query pods on the query node pool."
  value = yamlencode({
    nodeSelector = local.query_node_selector
    tolerations = [{
      key      = local.query_taint.key
      operator = "Equal"
      value    = local.query_taint.value
      effect   = local.query_taint.effect
    }]
  })
}
