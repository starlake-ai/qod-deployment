output "namespace" {
  description = "Namespace of the managers and query pods."
  value       = local.ns
}

output "lb_address" {
  description = "Load balancer address of Flight SQL (31338) and Quack (9494). Null until flightsql_allowed_cidrs is set, or with NodePort."
  value = local.expose_clients && local.is_lb ? try(
    compact([
      kubernetes_service_v1.client[0].status[0].load_balancer[0].ingress[0].hostname,
      kubernetes_service_v1.client[0].status[0].load_balancer[0].ingress[0].ip,
    ])[0],
    null,
  ) : null
}

output "node_ports" {
  description = "With lb_service_type = NodePort: the node port of each protocol, on the nodes running a manager. externalTrafficPolicy is Local so the NetworkPolicy sees the real client IP, and other nodes do not answer. List those nodes: kubectl -n <namespace> get pod -l app.kubernetes.io/name=quack-on-demand -o wide."
  value = local.expose_clients && !local.is_lb ? {
    for p in kubernetes_service_v1.client[0].spec[0].port : p.name => p.node_port
  } : {}
}

output "admin_ui_command" {
  description = "Port-forward to the REST API and admin UI, then open http://127.0.0.1:20900/ui/."
  value       = "kubectl -n ${local.ns} port-forward svc/${local.fullname} 20900:20900"
}

output "admin_password_command" {
  description = "Prints the admin password."
  value       = "kubectl -n ${local.ns} get secret qod-admin -o jsonpath='{.data.password}' | base64 -d"
}

output "tls_cert_pem" {
  description = "The managers' certificate (public). Self-signed by default: pin its SHA-256 fingerprint in DuckDB (see \"TLS fingerprint\" in the module README)."
  value       = nonsensitive(local.tls_cert_pem) # a certificate is public; only the variable carrying it is marked sensitive
}

output "telemetry_namespace" {
  description = "Namespace of the collector, and of Prometheus, Loki and Grafana with in_cluster or ovh. Null with telemetry_destination = none."
  value       = local.telemetry_enabled ? local.tns : null
}

output "grafana_command" {
  description = "Port-forward to Grafana, then open http://127.0.0.1:3000 (user admin). in_cluster and ovh only."
  value       = local.prometheus_here ? "kubectl -n ${local.tns} port-forward svc/qod-grafana 3000:80" : null
}

output "grafana_password_command" {
  description = "Prints the Grafana admin password. in_cluster and ovh only."
  value       = local.prometheus_here ? "kubectl -n ${local.tns} get secret qod-grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d" : null
}

output "service_account" {
  description = "Service account of the managers, which the query pods share: bind the object store identity to it (EKS Pod Identity association, Azure federated credential). Known at plan time."
  value       = { namespace = var.namespace, name = local.fullname }
}

output "collector_service_account" {
  description = "Service account of the OpenTelemetry Collector: bind the telemetry destination's identity to it. Null with telemetry_destination = none. Known at plan time."
  value       = local.telemetry_enabled ? { namespace = local.tns, name = local.collector_service_account } : null
}
