output "instance_ids" {
  description = "Instance ids, VM index order"
  value       = aws_instance.vm[*].id
}

output "key_name" {
  value = aws_key_pair.this.key_name
}

output "ami_id" {
  value = data.aws_ami.ubuntu.id
}
