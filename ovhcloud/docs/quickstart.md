# Quickstart: quack-on-demand on OVHcloud (single node)

This walks through going from an empty OVHcloud account to a running
quack-on-demand (QoD) FlightSQL endpoint serving queries against object
storage. It corresponds to DR-1 of the spec. For the security posture behind
each default, see [`docs/hardening.md`](hardening.md).

## 1. Prerequisites

- An OVHcloud account with a Public Cloud project.
- Terraform >= 1.7.
- An SSH keypair (the public half is uploaded to the instance; the private
  half is used for the SSH tunnel and for the smoke test).
- The `uv` tool on your workstation, so you can run the `qod` client CLI as
  `uvx qod@<version>` without a separate install step.

## 2. The one manual step: credentials

Terraform cannot create your OVH API credentials or your OpenStack user for
you: those are the one manual step. Create them once, before the first
`terraform apply`.

**OVH API keys.** Go to `https://www.ovh.com/auth/api/createToken` and create
a token with rights `GET/POST/PUT/DELETE /cloud/project/*`. Export the
resulting values in your shell:

```bash
export OVH_ENDPOINT=ovh-eu
export OVH_APPLICATION_KEY=<your application key>
export OVH_APPLICATION_SECRET=<your application secret>
export OVH_CONSUMER_KEY=<your consumer key>
```

**OpenStack user.** In the OVHcloud Control Panel, go to Public Cloud > Users
& Roles > Create user, and grant it the roles Compute Operator and Network
Operator. Download the resulting OpenRC file and source it:

```bash
source openrc.sh
```

These two credential sets are exported in the shell only. They are never
written into `terraform.tfvars`, and Terraform never persists them to disk on
your behalf (SR-6).

## 3. Configure

```bash
cp terraform.tfvars.example terraform.tfvars
```

Fill in at least:

- `service_name`: your OVHcloud Public Cloud project ID (the 32-character hex
  id, not the display name).
- `operator_cidr`: your workstation's CIDR (`your.ip/32`), which gets SSH
  access and, if you later opt in, REST/UI access.
- `flightsql_allowed_cidrs`: the CIDR(s) allowed to reach the FlightSQL port.
  This list is empty by default, so leaving it unset means nobody can connect.
- `ssh_public_key`: your SSH public key material.
- `admin_password`: the manager admin password. At least 12 characters, and
  not a default-like value such as `admin` (the host refuses to boot QoD
  otherwise, see SR-1 in the hardening doc).

## 4. Apply

```bash
terraform init && terraform apply
```

Expect the managed PostgreSQL cluster to be the long pole here: it typically
takes about 10 to 15 minutes to provision. Total wall-clock time, on a quiet
region, should stay under 25 minutes, which leaves headroom against the
30-minute AC-1 target.

## 5. Create the first tenant and pool

The REST/management API is not public by default (SR-3), so this goes
through an SSH tunnel:

```bash
IP=$(terraform output -raw manager_public_ip)
ssh -f -N -L 20900:localhost:20900 ubuntu@"$IP"
API_KEY=$(ssh ubuntu@"$IP" sudo grep '^QOD_API_KEY=' /etc/quack-on-demand.env | cut -d= -f2)
export QOD_MANAGER_URL=http://localhost:20900 QOD_API_KEY=$API_KEY

uvx qod@0.9.2 tenant create acme
uvx qod@0.9.2 database create --tenant acme --name lake --kind ducklake \
  --data-path "s3://$(terraform output -raw ducklake_bucket)/acme_lake"
uvx qod@0.9.2 pool create --tenant acme --db lake --pool bi --size 1 --dual 1
```

## 6. Connect and query

The FlightSQL edge listens on port 31338 with TLS on by default. The default
certificate is self-signed (evaluation posture), so clients must skip
verification. See [`docs/hardening.md`](hardening.md) (SR-2) for when a
self-signed certificate stops being acceptable and how to switch to a
provided one.

```bash
export QOD_HOST=$IP QOD_PORT=31338 QOD_TLS=true QOD_TLS_VERIFY=false
export QOD_TENANT=acme QOD_POOL=bi QOD_USER=admin QOD_SUPERUSER=true
read -rs -p "admin password: " QOD_PASSWORD && export QOD_PASSWORD
uvx qod@0.9.2 sql "CREATE TABLE t AS SELECT 42 AS answer; SELECT * FROM t;"
```

The `read -rs` prompt (rather than `export QOD_PASSWORD='...'`) keeps the
password out of shell history (SR-6).

## 7. Verify the deployment

The `test/smoke.sh` script runs the full set of acceptance checks (AC-1
through AC-8) against a live deployment:

```bash
read -rs -p "admin password: " QOD_SMOKE_ADMIN_PASSWORD && export QOD_SMOKE_ADMIN_PASSWORD
../test/smoke.sh
```

Run it from `ovhcloud/terraform/`. Pass `--only AC1,AC2` (comma-separated, no
spaces) to run a subset instead of the full suite.
