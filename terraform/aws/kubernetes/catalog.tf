# RDS reachable on 5432 from the cluster security group only. EKS attaches
# that group to the managed node groups' instances (the launch templates name
# no group), and the VPC CNI gives pods the node's groups, so managers and
# query pods are in it.
resource "aws_security_group" "rds" {
  name        = "${local.name}-eks-rds"
  description = "RDS PostgreSQL reachable only from the EKS cluster security group"
  vpc_id      = module.network.vpc_id

  ingress {
    description     = "PostgreSQL from the EKS nodes and pods"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_eks_cluster.this.vpc_config[0].cluster_security_group_id]
  }

  tags = { Name = "${local.name}-eks-rds" }
}

# The master user owns the qod database. RDS gives it rds_superuser, which
# carries CREATEDB (QoD creates one database per tenant) but is not a true
# PostgreSQL superuser.
module "rds" {
  source              = "../modules/rds"
  name                = local.name
  subnet_ids          = module.network.private_subnet_ids
  sg_id               = aws_security_group.rds.id
  instance_class      = var.db_instance_class
  username            = var.db_username
  allocated_storage   = var.db_allocated_storage
  skip_final_snapshot = var.db_skip_final_snapshot
}
