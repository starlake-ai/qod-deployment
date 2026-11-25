# Coolify host on a Hostinger VPS for the coolify/ compose stacks in this
# repo. Terraform provisions the VPS (Ubuntu + Coolify via post-install
# script) and optional DNS records; the quack-on-demand deployment itself is
# done through the Coolify panel following coolify/README.md.
#
# NOTE: the Hostinger provider has no firewall resource, and ufw on the VM
# cannot guard Docker-published ports (Docker writes iptables rules that
# bypass it). Configure Hostinger's external VPS firewall in hPanel right
# after apply - see README.

data "hostinger_vps_templates" "all" {}

data "hostinger_vps_data_centers" "all" {}

locals {
  template_ids = [
    for t in data.hostinger_vps_templates.all.templates :
    t.id if strcontains(lower(t.name), lower(var.template_name))
  ]
  data_center_ids = [
    for d in data.hostinger_vps_data_centers.all.data_centers :
    d.id if strcontains(
      lower(join(" ", compact([d.name, d.location, d.city, d.continent]))),
      lower(var.data_center_location)
    )
  ]
  # Lowest id on multiple matches, so the pick is deterministic across runs.
  template_id    = try(min(local.template_ids...), -1)
  data_center_id = try(min(local.data_center_ids...), -1)

  template_names    = join(", ", [for t in data.hostinger_vps_templates.all.templates : t.name])
  data_center_names = join(", ", [for d in data.hostinger_vps_data_centers.all.data_centers : "${d.name} (${d.city}, ${d.location})"])
}

resource "hostinger_vps_ssh_key" "operator" {
  name = "${var.name_prefix}-operator"
  key  = var.ssh_public_key
}

resource "hostinger_vps_post_install_script" "coolify" {
  name    = "${var.name_prefix}-coolify-install"
  content = file("${path.module}/templates/coolify-install.sh")
}

resource "hostinger_vps" "coolify" {
  plan                   = var.plan
  data_center_id         = local.data_center_id
  template_id            = local.template_id
  hostname               = var.hostname != "" ? var.hostname : null
  ssh_key_ids            = [hostinger_vps_ssh_key.operator.id]
  post_install_script_id = hostinger_vps_post_install_script.coolify.id

  lifecycle {
    precondition {
      condition     = length(local.template_ids) > 0
      error_message = "No OS template matches \"${var.template_name}\". Available: ${local.template_names}"
    }
    precondition {
      condition     = length(local.data_center_ids) > 0
      error_message = "No data center matches \"${var.data_center_location}\". Available: ${local.data_center_names}"
    }
  }
}

# Optional A records when the domain's DNS is hosted at Hostinger.
resource "hostinger_dns_record" "ui" {
  count = var.dns_zone != "" ? 1 : 0
  zone  = var.dns_zone
  name  = var.ui_dns_name
  type  = "A"
  value = hostinger_vps.coolify.ipv4_address
  ttl   = 300
}

resource "hostinger_dns_record" "flight" {
  count = var.dns_zone != "" ? 1 : 0
  zone  = var.dns_zone
  name  = var.flight_dns_name
  type  = "A"
  value = hostinger_vps.coolify.ipv4_address
  ttl   = 300
}
