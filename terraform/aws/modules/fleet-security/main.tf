# Security groups of a QoD fleet: one for every fleet VM, one for RDS.
#
# The NLB preserves the client IP for instance targets, so the client-facing
# filtering happens here, on the VMs, not on the load balancer:
#   - 31338 (FlightSQL) and 9494 (DuckDB quack:) from flightsql_allowed_cidrs
#     (empty by default: nothing reaches them until the operator opts in);
#   - 22 (SSH, via the NLB to manager 0) and, when rest_ui_public, 20900 from
#     operator_cidr;
#   - everything the fleet uses internally from the VPC CIDR: NLB health
#     checks, worker heartbeats (20900), node verdict calls (20901), manager
#     to node (21900), node to node for distributed queries (21901), and
#     ssh -J hops between VMs (22).

locals {
  intra_ports = toset(["22", "9494", "20900", "20901", "21900", "21901", "31338"])

  # The intra rules already open every port above to the VPC CIDR. A client or
  # operator range equal to it would be the same rule twice, which AWS refuses
  # (InvalidPermission.Duplicate): leave those out.
  client_cidrs      = toset([for c in var.flightsql_allowed_cidrs : c if c != var.vpc_cidr])
  operator_is_inner = var.operator_cidr == var.vpc_cidr
}

resource "aws_security_group" "vm" {
  name        = "${var.name}-fleet-vm"
  description = "quack-on-demand fleet VMs: managers + workers"
  vpc_id      = var.vpc_id
  tags        = { Name = "${var.name}-fleet-vm" }
}

resource "aws_vpc_security_group_egress_rule" "vm_all" {
  security_group_id = aws_security_group.vm.id
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
  description       = "Egress through the NAT gateway (image pulls, apt, S3, RDS)"
}

resource "aws_vpc_security_group_ingress_rule" "intra" {
  for_each          = local.intra_ports
  security_group_id = aws_security_group.vm.id
  ip_protocol       = "tcp"
  from_port         = tonumber(each.value)
  to_port           = tonumber(each.value)
  cidr_ipv4         = var.vpc_cidr
  description       = "Fleet-internal and NLB health checks: ${each.value}"
}

resource "aws_vpc_security_group_ingress_rule" "ssh_operator" {
  count             = local.operator_is_inner ? 0 : 1
  security_group_id = aws_security_group.vm.id
  ip_protocol       = "tcp"
  from_port         = 22
  to_port           = 22
  cidr_ipv4         = var.operator_cidr
  description       = "SSH from the operator (through the NLB to manager 0)"
}

resource "aws_vpc_security_group_ingress_rule" "rest_ui" {
  count             = var.rest_ui_public && !local.operator_is_inner ? 1 : 0
  security_group_id = aws_security_group.vm.id
  ip_protocol       = "tcp"
  from_port         = 20900
  to_port           = 20900
  cidr_ipv4         = var.operator_cidr
  description       = "REST/UI from the operator (rest_ui_public)"
}

resource "aws_vpc_security_group_ingress_rule" "flightsql" {
  for_each          = local.client_cidrs
  security_group_id = aws_security_group.vm.id
  ip_protocol       = "tcp"
  from_port         = 31338
  to_port           = 31338
  cidr_ipv4         = each.value
  description       = "FlightSQL clients"
}

resource "aws_vpc_security_group_ingress_rule" "quack" {
  for_each          = local.client_cidrs
  security_group_id = aws_security_group.vm.id
  ip_protocol       = "tcp"
  from_port         = 9494
  to_port           = 9494
  cidr_ipv4         = each.value
  description       = "DuckDB quack: clients"
}

moved {
  from = aws_vpc_security_group_ingress_rule.ssh_operator
  to   = aws_vpc_security_group_ingress_rule.ssh_operator[0]
}

resource "aws_security_group" "rds" {
  name        = "${var.name}-fleet-rds"
  description = "RDS PostgreSQL reachable only from the fleet VMs"
  vpc_id      = var.vpc_id
  tags        = { Name = "${var.name}-fleet-rds" }
}

resource "aws_vpc_security_group_ingress_rule" "rds_from_vms" {
  security_group_id            = aws_security_group.rds.id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  referenced_security_group_id = aws_security_group.vm.id
  description                  = "PostgreSQL from the fleet VMs (managers and nodes)"
}
