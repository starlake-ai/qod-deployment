resource "random_password" "db" {
  length  = 24
  special = false # RDS master password disallows several specials; keep alnum
}

resource "aws_db_subnet_group" "this" {
  name       = "${var.name}-db"
  subnet_ids = var.subnet_ids
  tags       = { Name = "${var.name}-db" }
}

resource "aws_db_instance" "this" {
  identifier     = "${var.name}-pg"
  engine         = "postgres"
  engine_version = "17"
  instance_class = var.instance_class

  allocated_storage     = var.allocated_storage
  max_allocated_storage = var.max_allocated_storage > 0 ? var.max_allocated_storage : null
  storage_type          = "gp3"
  storage_encrypted     = true

  db_name  = var.db_name
  username = var.username
  password = random_password.db.result

  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [var.sg_id]
  publicly_accessible    = false
  availability_zone      = var.availability_zone
  multi_az               = false

  skip_final_snapshot       = var.skip_final_snapshot
  final_snapshot_identifier = var.skip_final_snapshot ? null : "${var.name}-pg-final"
  apply_immediately         = true

  tags = { Name = "${var.name}-pg" }

  lifecycle {
    # The zone counts at creation only: RDS cannot move a database to another
    # zone in place, so a changed value would destroy it and its data.
    ignore_changes = [availability_zone]
  }
}
