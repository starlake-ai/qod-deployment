# The vRack network the cluster, the database and the load balancers share.
# Terraform owns it and its gateway, so destroy leaves nothing behind (without
# a private network MKS creates a k8s-cluster-<id> network and gateway that
# outlive the cluster).
module "network" {
  source = "../modules/network"

  service_name   = var.service_name
  region         = var.region
  name           = var.name
  cidr           = var.network_cidr
  enable_gateway = true # MKS requires a gateway on the subnet; the load balancers' floating IPs use it
  gateway_model  = var.gateway_model
  vlan_id        = var.vlan_id
}
