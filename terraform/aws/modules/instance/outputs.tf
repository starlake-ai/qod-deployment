output "public_ip" {
  description = "Elastic IP, null in private network mode"
  value       = var.public ? aws_eip.manager[0].public_ip : null
}

output "private_ip" {
  value = aws_instance.manager.private_ip
}

output "instance_id" {
  value = aws_instance.manager.id
}
