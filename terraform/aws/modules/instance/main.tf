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
  user_data              = var.user_data
  # Private network mode: no public IP at all; egress goes through the NAT.
  associate_public_ip_address = var.public
  # cloud-init only runs at first boot, so a user_data change must recreate the
  # instance to actually re-bootstrap (otherwise it's a no-op in-place update).
  user_data_replace_on_change = true

  # IMDSv2 only, one hop. Containers run on the host network, so the hop
  # limit does not keep them away from IMDS: cloud-init's nftables rule (TCP
  # 80 to 169.254.169.254 from non-root) does.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  # A newer Ubuntu AMI alone does not replace the instance; a changed script
  # does (user_data_replace_on_change), and the replacement boots the newest.
  lifecycle {
    ignore_changes = [ami]
  }

  root_block_device {
    volume_size = 30
    volume_type = "gp3"
    encrypted   = true
  }

  tags = { Name = "${var.name}-manager" }
}

# Persistent data volume for the local modes; cloud-init waits for it.
resource "aws_volume_attachment" "data" {
  count       = var.attach_data_volume ? 1 : 0
  device_name = "/dev/sdf"
  volume_id   = var.data_volume_id
  instance_id = aws_instance.manager.id
}

resource "aws_eip" "manager" {
  count    = var.public ? 1 : 0
  instance = aws_instance.manager.id
  domain   = "vpc"
  tags     = { Name = "${var.name}-eip" }
}
