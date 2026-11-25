locals {
  # Public: SSH from the operator, REST/UI + FlightSQL from anywhere (the
  # original single-node posture). Private: everything from the private
  # ranges only (the VPC plus any VPN/peering CIDRs).
  ssh_cidrs = var.public_ingress ? [var.operator_cidr] : var.private_ingress_cidrs
  app_cidrs = var.public_ingress ? ["0.0.0.0/0"] : var.private_ingress_cidrs
}

resource "aws_security_group" "ec2" {
  name        = "${var.name}-ec2"
  description = "quack-on-demand manager: SSH + REST/UI + FlightSQL"
  vpc_id      = var.vpc_id

  ingress {
    description = "SSH"
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = local.ssh_cidrs
  }

  ingress {
    description = "REST + UI"
    from_port   = 20900
    to_port     = 20900
    protocol    = "tcp"
    cidr_blocks = local.app_cidrs
  }

  ingress {
    description = "FlightSQL edge (gRPC/TLS)"
    from_port   = 31338
    to_port     = 31338
    protocol    = "tcp"
    cidr_blocks = local.app_cidrs
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "${var.name}-ec2" }
}

resource "aws_security_group" "rds" {
  name        = "${var.name}-rds"
  description = "RDS PostgreSQL reachable only from the manager EC2 SG"
  vpc_id      = var.vpc_id

  ingress {
    description     = "PostgreSQL from manager"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_security_group.ec2.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "${var.name}-rds" }
}
