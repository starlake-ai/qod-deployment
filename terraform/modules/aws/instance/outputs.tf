output "public_ip" {
  value = aws_eip.manager.public_ip
}

output "instance_id" {
  value = aws_instance.manager.id
}
