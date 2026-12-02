output "namespace" {
  value = module.qod.namespace
}

output "lb_address" {
  description = "Flight SQL (31338) and Quack (9494) address. Null until flightsql_allowed_cidrs is set."
  value       = module.qod.lb_address
}

output "node_ports" {
  description = "With NodePort: node port per protocol, on the nodes running a manager (externalTrafficPolicy Local keeps the client IP for the NetworkPolicy). List them: kubectl -n <namespace> get pod -l app.kubernetes.io/name=quack-on-demand -o wide."
  value       = module.qod.node_ports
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

output "grafana_command" {
  value = module.qod.grafana_command
}

output "grafana_password_command" {
  value = module.qod.grafana_password_command
}

output "postgres_host" {
  value = try(local.postgres.host, null)
}

output "s3_endpoint" {
  value = local.s3.endpoint
}

output "data_path" {
  value = local.data_path
}

output "query_pool_placement" {
  description = "Paste under a pool's cohorts[].placement in the topology manifest (qod manifest export / import) to keep its query pods on your query nodes."
  value = yamlencode({
    nodeSelector = var.query_node_selector
    tolerations = [for t in var.query_tolerations : merge(
      { key = t.key, operator = t.operator, effect = t.effect },
      t.value != "" ? { value = t.value } : {},
    )]
  })
}
