output "ids" {
  value = openstack_compute_instance_v2.vm[*].id
}

output "names" {
  value = openstack_compute_instance_v2.vm[*].name
}
