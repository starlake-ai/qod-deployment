# hostinger-coolify: a Coolify host on a Hostinger VPS

Provisions one Hostinger KVM VPS running [Coolify](https://coolify.io)
(installed by a post-install script on plain Ubuntu), plus optional A
records when your domain's DNS is hosted at Hostinger. Terraform stops at
the infrastructure line: it hands you a ready Coolify panel, and the
quack-on-demand deployment itself is done through that panel following
[coolify/README.md](../../coolify/README.md).

Compare with [aws/single-node](../aws/single-node/) (same VM shape, no
Coolify, RDS catalog by default), [ovhcloud](../ovhcloud/) (the same on
OVHcloud Public Cloud) and [aws/eks](../aws/eks/) (Kubernetes).

## What it creates

| Resource | Purpose |
|---|---|
| `hostinger_vps` | KVM 2 by default (2 vCPU / 8 GB / 100 GB NVMe), Ubuntu 24.04 |
| `hostinger_vps_ssh_key` | Your public key, attached as root login |
| `hostinger_vps_post_install_script` | Installs Coolify on first boot (logs to `/var/log/qod-coolify-init.log`) |
| `hostinger_dns_record` (x2, optional) | `qod.<zone>` and `flight.<zone>` A records when `dns_zone` is set |

Template and data center are picked by case-insensitive name match
(`template_name`, `data_center_location`); a failed match fails the plan
with the list of available options. There is no separate data disk: a
Hostinger VPS is one NVMe volume, so leave the compose stack's
`DUCKLAKE_VOLUME` at its named-volume default and use Hostinger snapshots
for backups.

## Deploy

Get an API token from hPanel (Profile -> API), then:

```bash
cd terraform/hostinger-coolify
cp terraform.tfvars.example terraform.tfvars   # set data_center_location + ssh_public_key
export TF_VAR_hostinger_api_token="..."
terraform init
terraform apply
```

Provisioning + the post-install script take a few minutes after apply
returns. Then:

1. **Firewall first.** The provider has no firewall resource and `ufw` on
   the VM cannot guard Docker-published ports (Docker bypasses it in
   iptables). In hPanel -> VPS -> Firewall, create a group with:
   - `22`, `8000`, `6001`, `6002` from your IP only (SSH + Coolify panel);
   - `80`, `443`, `31338` from anywhere (Traefik + FlightSQL);
   and activate it on the VPS.
2. Open `coolify_dashboard_url` from the outputs and **create the root
   account immediately** (the onboarding page is unauthenticated until you
   do). Pick **Localhost** as the server.
3. Follow [coolify/README.md](../../coolify/README.md) from "Before you
   start": add this repo as the Git source, create the Docker Compose
   resource pointing at `/coolify/compose.direct.yml`, paste the generated
   secrets, deploy. The README's `ufw` step is replaced by the hPanel
   firewall above. If you set `dns_zone`, use `qod.<zone>` as
   `QUACK_UI_FQDN`.

## Sizing

KVM 2 (8 GB) fits Coolify (~0.5-1 GiB), the manager JVM, a couple of DuckDB
nodes, and the bundled Postgres for the SF=1 demo. For bigger scale factors
or more nodes, move up a plan (`plan` variable; list them with
`terraform console` -> `data.hostinger_vps_plans.all.plans` after adding
that data source, or hPanel's plan picker).

## State and teardown

- Everything (catalog + parquet) lives on the single VPS disk in Docker
  volumes. Snapshot the VPS in hPanel before risky changes; a template
  rebuild or `terraform destroy` wipes it all.
- `terraform destroy` cancels the VPS subscription via the API.
