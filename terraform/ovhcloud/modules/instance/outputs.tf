output "public_ip" {
  description = "Ext-Net IPv4, null in private network mode"
  value       = local.public_ip
}

output "private_ip" {
  description = "IPv4 on the private network"
  value       = local.private_ip
}

output "instance_id" {
  value = openstack_compute_instance_v2.qod.id
}
