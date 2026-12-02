output "vpc_id" {
  value = aws_vpc.this.id
}

output "public_subnet_ids" {
  value = aws_subnet.public[*].id
}

output "private_subnet_ids" {
  value = aws_subnet.private[*].id
}

output "s3_endpoint_id" {
  value = var.enable_s3_endpoint ? aws_vpc_endpoint.s3[0].id : ""
}

output "public_subnet_azs" {
  value = aws_subnet.public[*].availability_zone
}

output "private_subnet_azs" {
  value = aws_subnet.private[*].availability_zone
}

# The private subnets' route table (none without enable_private_subnets): for
# a gateway endpoint a stack adds on top, such as S3 Express.
output "private_route_table_ids" {
  value = aws_route_table.private[*].id
}
