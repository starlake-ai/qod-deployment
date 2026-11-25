output "dns_name" {
  value = aws_lb.this.dns_name
}

output "internal" {
  value = aws_lb.this.internal
}

output "client_ports" {
  description = "Client listener ports (31338, 9494, and 20900 when rest_ui_public)"
  value       = local.client_ports
}
