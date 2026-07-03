data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"] # Canonical

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd/ubuntu-jammy-22.04-amd64-server-*"]
  }
  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

resource "aws_key_pair" "this" {
  key_name   = "${var.name}-key"
  public_key = var.ssh_public_key
}

resource "aws_instance" "manager" {
  ami                    = data.aws_ami.ubuntu.id
  instance_type          = var.instance_type
  subnet_id              = var.subnet_id
  vpc_security_group_ids = [var.sg_id]
  key_name               = aws_key_pair.this.key_name
  iam_instance_profile   = var.instance_profile_name != "" ? var.instance_profile_name : null
  user_data              = var.user_data
  # cloud-init only runs at first boot, so a user_data change must recreate the
  # instance to actually re-bootstrap (otherwise it's a no-op in-place update).
  user_data_replace_on_change = true

  root_block_device {
    volume_size = 30
    volume_type = "gp3"
    encrypted   = true
  }

  tags = { Name = "${var.name}-manager" }
}

resource "aws_eip" "manager" {
  instance = aws_instance.manager.id
  domain   = "vpc"
  tags     = { Name = "${var.name}-eip" }
}
