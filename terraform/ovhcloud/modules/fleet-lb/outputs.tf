output "address" {
  description = "Client address: the floating IP in public mode, the private VIP otherwise"
  value       = var.public ? openstack_networking_floatingip_v2.lb[0].address : openstack_lb_loadbalancer_v2.lb.vip_address
}

output "vip_address" {
  value = openstack_lb_loadbalancer_v2.lb.vip_address
}

output "listener_ports" {
  description = "Listener name => port, for the listeners that exist"
  value       = { for k, v in local.listeners : k => v.port }
}
