output "instance_ids" {
  description = "Instance ids, VM index order"
  value       = aws_instance.vm[*].id
}
