output "vm_sg_id" {
  value = aws_security_group.vm.id
}

output "rds_sg_id" {
  value = aws_security_group.rds.id
}
