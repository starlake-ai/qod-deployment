# Client entry point of a QoD fleet: one Network Load Balancer in front of the
# manager VMs. TCP passthrough, so FlightSQL gRPC streams and DuckDB quack:
# sessions stay pinned to the manager they opened on; every manager serves
# every tenant (HA, shared control plane in PostgreSQL).
#
# Instance targets preserve the client IP: the fleet VMs' security group does
# the client filtering. Health checks hit each manager's GET /health on 20900
# from inside the VPC.

locals {
  # Target group names are capped at 32 characters.
  tg_prefix    = substr(var.name, 0, 20)
  client_ports = concat([31338, 9494], var.rest_ui_public ? [20900] : [])
  attachments = merge([
    for port in local.client_ports : {
      for i in range(var.manager_count) : "${port}-${i}" => { port = port, index = i }
    }
  ]...)
}

resource "aws_lb" "this" {
  name                             = "${local.tg_prefix}-fleet"
  load_balancer_type               = "network"
  internal                         = var.internal
  subnets                          = var.subnet_ids
  enable_cross_zone_load_balancing = true
  tags                             = { Name = "${var.name}-fleet" }
}

resource "aws_lb_target_group" "client" {
  for_each    = toset([for p in local.client_ports : tostring(p)])
  name        = "${local.tg_prefix}-${each.value}"
  port        = tonumber(each.value)
  protocol    = "TCP"
  target_type = "instance"
  vpc_id      = var.vpc_id

  # A manager that dies takes its open sessions with it; give the rest a
  # moment to drain on a planned stop instead of the 300 s default.
  deregistration_delay = 30

  health_check {
    protocol            = "HTTP"
    port                = "20900"
    path                = "/health"
    matcher             = "200"
    interval            = 10
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }
}

resource "aws_lb_listener" "client" {
  for_each          = aws_lb_target_group.client
  load_balancer_arn = aws_lb.this.arn
  port              = each.value.port
  protocol          = "TCP"

  default_action {
    type             = "forward"
    target_group_arn = each.value.arn
  }
}

resource "aws_lb_target_group_attachment" "client" {
  for_each         = local.attachments
  target_group_arn = aws_lb_target_group.client[tostring(each.value.port)].arn
  target_id        = var.manager_instance_ids[each.value.index]
  port             = each.value.port
}

# SSH entry: port 22 of the NLB reaches manager 0 only; the other VMs are one
# `ssh -J` hop away on their private IPs.
resource "aws_lb_target_group" "ssh" {
  name        = "${local.tg_prefix}-ssh"
  port        = 22
  protocol    = "TCP"
  target_type = "instance"
  vpc_id      = var.vpc_id

  health_check {
    protocol = "TCP"
    port     = "22"
  }
}

resource "aws_lb_listener" "ssh" {
  load_balancer_arn = aws_lb.this.arn
  port              = 22
  protocol          = "TCP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.ssh.arn
  }
}

resource "aws_lb_target_group_attachment" "ssh" {
  target_group_arn = aws_lb_target_group.ssh.arn
  target_id        = var.manager_instance_ids[0]
  port             = 22
}
