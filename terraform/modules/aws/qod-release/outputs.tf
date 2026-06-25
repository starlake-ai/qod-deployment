output "namespace" {
  description = "Kubernetes namespace the release is installed into"
  value       = kubernetes_namespace.this.metadata[0].name
}
