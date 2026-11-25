output "vm_sg_id" {
  value = aws_security_group.vm.id
}

output "rds_sg_id" {
  value = aws_security_group.rds.id
}

output "client_rule_cidrs" {
  description = "Ranges that got their own FlightSQL / quack: rules (the VPC CIDR is covered by the intra rules)"
  value       = sort(keys(aws_vpc_security_group_ingress_rule.flightsql))
}

output "operator_rule_count" {
  value = length(aws_vpc_security_group_ingress_rule.ssh_operator)
}
