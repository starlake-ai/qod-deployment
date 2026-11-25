output "network_openstack_id" {
  description = "Regional OpenStack id of the private network (what nodes{} and openstack_* resources expect)"
  value       = ovh_cloud_project_network_private.net.regions_openstack_ids[var.region]
}

output "subnet_id" {
  description = "Private subnet id"
  value       = ovh_cloud_project_network_private_subnet_v2.subnet.id
}

output "cidr" {
  description = "Private subnet CIDR"
  value       = var.cidr
}

output "gateway_ids" {
  description = "Public Cloud Gateway id (one element in private network mode, empty otherwise)"
  value       = ovh_cloud_project_gateway.gw[*].id
}
