# The fleet VMs: vm_count EC2 instances. VM i runs a QoD fleet
# worker; the first manager_count VMs also run a manager (decided by the
# cloud-init each one gets). No public IPs: egress through the NAT gateway,
# clients through the NLB.

data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"] # Canonical

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-${var.ami_arch}-server-*"]
  }
  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

resource "aws_key_pair" "this" {
  key_name   = "${var.name}-fleet-key"
  public_key = var.ssh_public_key
}

resource "aws_instance" "vm" {
  count                       = var.vm_count
  ami                         = data.aws_ami.ubuntu.id
  instance_type               = var.instance_type
  subnet_id                   = var.subnet_ids[count.index]
  private_ip                  = var.private_ips[count.index]
  vpc_security_group_ids      = [var.sg_id]
  key_name                    = aws_key_pair.this.key_name
  iam_instance_profile        = var.iam_instance_profile
  associate_public_ip_address = false
  user_data                   = var.user_data[count.index]
  # cloud-init only runs at first boot: a replaced VM must boot the new script.
  user_data_replace_on_change = true

  # IMDSv2 only, one hop. Containers run on the host network, so the hop
  # limit does not keep them away from IMDS: cloud-init's nftables rule (TCP
  # 80 to 169.254.169.254 from non-root) does.
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_size = 30
    volume_type = "gp3"
    encrypted   = true
  }

  tags = {
    Name = "${var.name}-vm-${count.index}"
    Role = count.index < var.manager_count ? "manager+worker" : "worker"
  }

  # A fleet is upgraded one VM at a time (see the README), so an apply never
  # replaces VMs on its own: a changed script (qod_version, manager_count,
  # TLS material) or a newer Ubuntu image reaches a VM only when that VM is
  # replaced on purpose, with terraform apply -replace.
  lifecycle {
    ignore_changes = [ami, user_data]
  }
}
