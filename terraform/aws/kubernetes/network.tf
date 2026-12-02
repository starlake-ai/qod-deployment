# Two public subnets (the NLBs, the NAT gateway) and two private subnets (the
# nodes, their pods, the EKS control plane ENIs, RDS), one NAT gateway, and the
# free S3 gateway endpoint so bucket traffic skips the NAT.
module "network" {
  source                 = "../modules/network"
  name                   = local.name
  vpc_cidr               = var.vpc_cidr
  enable_private_subnets = true
}

locals {
  # The in-tree AWS cloud provider puts internet-facing load balancers in
  # subnets tagged kubernetes.io/role/elb, internal ones in
  # kubernetes.io/role/internal-elb; the cluster tag scopes the subnets to this
  # cluster. Tagged here, so the network module stays as the fleet stack uses it.
  # Keys are known at plan time (two subnets of each kind), the ids are not.
  subnet_tags = merge(
    { for i in range(2) : "public-${i}-elb" => { kind = "public", index = i, key = "kubernetes.io/role/elb", value = "1" } },
    { for i in range(2) : "private-${i}-internal-elb" => { kind = "private", index = i, key = "kubernetes.io/role/internal-elb", value = "1" } },
    { for i in range(2) : "public-${i}-cluster" => { kind = "public", index = i, key = "kubernetes.io/cluster/${local.name}", value = "shared" } },
    { for i in range(2) : "private-${i}-cluster" => { kind = "private", index = i, key = "kubernetes.io/cluster/${local.name}", value = "shared" } },
  )
}

resource "aws_ec2_tag" "subnet" {
  for_each = local.subnet_tags

  resource_id = each.value.kind == "public" ? module.network.public_subnet_ids[each.value.index] : module.network.private_subnet_ids[each.value.index]
  key         = each.value.key
  value       = each.value.value
}
