output "public_ip" {
  value = local.public_ip
}

output "instance_id" {
  value = openstack_compute_instance_v2.qod.id
}
