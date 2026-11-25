output "secgroup_name" {
  description = "Security group name to attach to the instance"
  value       = openstack_networking_secgroup_v2.qod.name
}
