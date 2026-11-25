# Persistent data volume for the single-node local modes (ducklake_storage =
# "local", postgres_mode = "local"). A separate resource from the instance, so
# an instance replacement (any user_data change replaces it) reattaches the
# same data. cloud-init formats it only when it carries no filesystem yet.
resource "aws_ebs_volume" "data" {
  availability_zone = var.availability_zone
  size              = var.size_gb
  type              = var.type
  encrypted         = true
  tags              = { Name = "${var.name}-data" }
}
