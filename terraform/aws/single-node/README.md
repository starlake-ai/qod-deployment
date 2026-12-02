# quack-on-demand — single-node on AWS

Provisions **one EC2 instance** that runs the `starlakeai/quack-on-demand`
Docker image under systemd (`LocalQuackBackend`: quack nodes run as child
processes inside the manager container). Three setup options pick the rest:

| Variable | Values (default first) | What changes |
|---|---|---|
| `ducklake_storage` | `s3`, `local` | DuckLake parquet on an S3 bucket, or on a persistent EBS volume mounted at `/srv/qod-data` |
| `postgres_mode` | `managed`, `local` | Catalog + `qodstate_*` control plane on RDS PostgreSQL 16, or in a PostgreSQL container on the instance (127.0.0.1 only, data on the EBS volume) |
| `network_mode` | `public`, `private` | Public subnet + Elastic IP, or a private subnet with no public IP and egress through a NAT gateway |

Every container (manager, one-shot TPC loaders, local PostgreSQL) uses the
host network, so ports, `127.0.0.1` and paths mean the same thing on the host
and inside the containers. Nothing is built on the box.

## Architecture

Clients reach the manager on 31338 from `flightsql_allowed_cidrs` only. The
operator uses SSH from `operator_cidr` and tunnels 20900, unless
`rest_ui_public` opens it. The manager runs its quack nodes as child
processes, with the catalog in RDS or a local container and the data in S3
or on the EBS volume. In private mode the instance has no public IP and
leaves through the NAT gateway.

```mermaid
flowchart LR
  client(["Clients"])
  operator(["Operator"])
  vpn(["VPN or peered hosts<br/>network_mode = private"])
  subgraph vpc["VPC 10.42.0.0/16"]
    igw["Internet gateway"]
    eip["Elastic IP<br/>network_mode = public"]
    nat["NAT gateway<br/>network_mode = private"]
    s3ep["S3 gateway endpoint"]
    subgraph sn["Public subnet, or private subnet when network_mode = private"]
      subgraph ec2["EC2 t3.large, Ubuntu 22.04"]
        mgr["qod-manager container<br/>systemd, host network"]
        qn["Quack nodes<br/>child processes"]
        lpg[("PostgreSQL container<br/>127.0.0.1, postgres_mode = local")]
        logs["journald<br/>container logs"]
      end
      ebs[("EBS gp3 data volume<br/>/srv/qod-data, local modes")]
      rds[("RDS PostgreSQL 16<br/>postgres_mode = managed")]
    end
  end
  s3[("S3 bucket, DuckLake data<br/>ducklake_storage = s3")]
  key["IAM user access key<br/>scoped to the bucket"]

  client -->|"31338 Flight SQL<br/>flightsql_allowed_cidrs"| eip
  operator -->|"22 SSH, operator_cidr<br/>20900 tunnel, or rest_ui_public"| eip
  vpn -->|"22, 20900, 31338<br/>vpc_cidr + private_access_cidrs"| mgr
  eip --> mgr
  mgr --> qn
  mgr -->|"5432 catalog"| rds
  mgr -->|"catalog"| lpg
  lpg --> ebs
  qn -->|"parquet, ducklake_storage = local"| ebs
  qn -->|"S3 API"| s3ep
  s3ep --> s3
  key -.->|"static key in env file"| qn
  mgr -.->|"logs"| logs
  mgr -->|"egress, private mode"| nat
  nat --> igw
```

## What gets created

| Module | Resources |
|---|---|
| `network` | VPC `10.42.0.0/16`, 2 public subnets (2 AZs: RDS needs ≥2), internet gateway, route table, S3 gateway endpoint. `private`: plus 2 private subnets and a NAT gateway |
| `security` | EC2 SG + RDS SG (5432 from the EC2 SG only). `public`: 22 from `operator_cidr`, 31338 from `flightsql_allowed_cidrs` (none by default), 20900 from `operator_cidr` only with `rest_ui_public = true`. `private`: all three from the VPC CIDR plus `private_access_cidrs` |
| `rds` | `managed` only: RDS PostgreSQL 16 (`db.t3.medium`), database `qod`, private, generated master password |
| `s3` | `s3` only: DuckLake bucket (public access blocked, encrypted) + scoped IAM user + access key. With `s3_access_logging = true` (off by default): a second bucket that receives the DuckLake bucket's server access logs under `access/` |
| `data-volume` | either local mode: encrypted gp3 EBS volume (`data_volume_size_gb`, default 100), separate from the instance so it survives replacement |
| `instance` | EC2 (`t3.large`, Ubuntu 22.04) + cloud-init bootstrap; `public`: Elastic IP |

~26 resources with the defaults.

---

## Prerequisites

1. **Terraform ≥ 1.5** — `terraform version`
2. **AWS credentials** with permission to create the resources above. Any one of:
   - Environment variables: `export AWS_ACCESS_KEY_ID=… AWS_SECRET_ACCESS_KEY=… AWS_REGION=eu-west-3`
   - AWS SSO / a named profile: set `aws_profile` in `terraform.tfvars` (below), or `export AWS_PROFILE=…`
   - Verify with: `aws sts get-caller-identity`
3. **An SSH key pair** for logging into the instance (Step 1 creates a dedicated one).

---

## Step 1 — Create a dedicated SSH key

A throwaway key scoped to this deployment keeps it isolated from your personal keys:

```bash
ssh-keygen -t ed25519 -f ~/.ssh/qod-aws -N "" -C "qod-aws"
# Private key: ~/.ssh/qod-aws   (you SSH with this)
# Public key:  ~/.ssh/qod-aws.pub  (goes into terraform.tfvars)
```

`-N ""` makes it passphrase-less so SSH is non-interactive. Print the public key
for the next step:

```bash
cat ~/.ssh/qod-aws.pub
```

## Step 2 — Find your public IPv4

SSH is locked to your address. AWS security-group `cidr_blocks` are IPv4, so force IPv4:

```bash
curl -4 -s ifconfig.me ; echo
```

Use the result as `<your-ip>/32` below. (Home ISP addresses change — see Troubleshooting.)

## Step 3 — Write `terraform.tfvars`

```bash
cp terraform.tfvars.example terraform.tfvars
```

Edit it so it reads (substitute your IP and the public key from Step 1):

```hcl
region         = "eu-west-3"
operator_cidr  = "203.0.113.10/32"
ssh_public_key = "ssh-ed25519 AAAA... qod-aws"
admin_password = "a-long-random-password"     # required: 12+ characters, not a default-like value

flightsql_allowed_cidrs = ["203.0.113.10/32"] # FlightSQL is closed until you list ranges here
# rest_ui_public        = true                 # open REST/UI (20900) to operator_cidr; default false = SSH tunnel only

# Optional overrides (defaults shown):
# aws_profile       = "my-profile"   # if you use a named AWS profile
# instance_type     = "t3.large"
# db_instance_class = "db.t3.medium"
# qod_version       = "0.14.2"        # image tag: exact release or "latest"
# ducklake_storage  = "s3"            # or "local" (persistent EBS volume)
# postgres_mode     = "managed"       # or "local" (PostgreSQL container on the box)
# network_mode      = "public"        # or "private" (no public IP, NAT egress)
```

> `terraform.tfvars` holds your IP, public key and admin password and is **gitignored**: it is never committed.

### Benchmark profile

`terraform.tfvars.bench.example` is the iso-resource benchmark profile
(i4i.16xlarge, DuckLake on S3, access logging on, eu-west-3); the harness
lives in the qod-bench repo.

## Step 4 — Init, plan, apply

```bash
terraform init        # downloads aws + random providers
terraform plan        # review (~26 resources to add with the defaults)
terraform apply       # type "yes" to confirm
```

RDS dominates the wall time (~5–10 min). When `apply` finishes it prints the outputs.

## Step 5 — Wait for the bootstrap to finish

The instance is reachable before cloud-init has finished provisioning. Block until
it's done:

```bash
IP=$(terraform output -raw manager_public_ip)
ssh -i ~/.ssh/qod-aws ubuntu@"$IP" 'sudo cloud-init status --wait'
```

First boot takes a few minutes: apt installs Docker and the postgres client, the
data volume is formatted (first time only) and mounted when a local mode needs
it, then systemd pulls the pinned image (`qod_image:qod_version`, about 1 GB)
and starts it; the manager runs Liquibase against the catalog.

In `network_mode = "private"` the instance has no public IP: run these
commands from a host that reaches the VPC (VPN, peered VPC, bastion), with
`IP=$(terraform output -raw manager_private_ip)`.

## Step 6 — Verify the service

```bash
# is the systemd unit up?
ssh -i ~/.ssh/qod-aws ubuntu@"$IP" 'sudo systemctl is-active quack-on-demand'   # -> active

# boot logs (image pull, Liquibase, "REST" + "FlightSQL edge" listeners)
ssh -i ~/.ssh/qod-aws ubuntu@"$IP" 'sudo journalctl CONTAINER_NAME=qod-manager --no-pager | tail -40'
# the unit itself (database wait, image pull, first-boot steps)
ssh -i ~/.ssh/qod-aws ubuntu@"$IP" 'sudo journalctl -u quack-on-demand --no-pager | tail -40'

# health check on the box (REST/UI is plain HTTP, and closed from outside by default)
ssh -i ~/.ssh/qod-aws ubuntu@"$IP" 'curl -s http://127.0.0.1:20900/health'   # -> {"status":"ok",...}
```

## Step 7 — Log in

Admin credentials are the `admin_username` (default `admin@localhost.local,admin`)
and `admin_password` (required, no default) variables. QoD 0.14 has no static
API key (a `QOD_API_KEY` is ignored): scripts use a personal access token
(`qod auth pat create`). The box refuses to start QoD with a default-like
admin password.

REST/UI is closed from outside unless `rest_ui_public = true`. Otherwise
tunnel it (add `-L 31338:localhost:31338` to use `qod sql` through the same
tunnel):

```bash
ssh -i ~/.ssh/qod-aws -f -N -L 20900:localhost:20900 ubuntu@"$IP"
```

A fresh install has no tenant, and FlightSQL refuses queries until a tenant,
a database and a pool exist (the TPC loaders create their own). Create them
with the `qod` CLI shipped in the manager container:

```bash
ssh -i ~/.ssh/qod-aws -t ubuntu@"$IP"
sudo docker exec -it qod-manager qod login --url http://127.0.0.1:20900          # user admin
sudo docker exec -it qod-manager qod tenant create acme --display-name Acme
sudo docker exec -it qod-manager qod database create --tenant acme --name lake   # database acme_lake
sudo docker exec -it qod-manager qod pool create --tenant acme --db acme_lake --pool bi --size 1 --dual 1
```

- **UI:** open `http://localhost:20900/ui/` (tunnel) or `http://<IP>:20900/ui/`
  (`rest_ui_public = true`). Log in as `admin` (or `admin@localhost.local`)
  with your `admin_password`.
- **FlightSQL:** from a range in `flightsql_allowed_cidrs`, connect a client to `<IP>:31338` over TLS with verification
  **disabled** (the edge cert is self-signed). Authenticate with the admin
  credentials plus the gRPC headers `tenant`, `pool`, and (for the system-realm
  `admin` user) `superuser=true`. A `SELECT 1` proves the manager spawned a quack
  node and routed through it.

---

## Outputs

All connection details are Terraform outputs. Run these from this directory
(`terraform/aws/single-node/`):

```bash
terraform output                       # all outputs (sensitive ones show as <sensitive>)
terraform output -raw flightsql_endpoint   # e.g. 198.51.100.7:31338  (unquoted, script-friendly)
terraform output -raw admin_password       # reveal a sensitive value
terraform output -json                 # everything incl. secrets, e.g.:
terraform output -json | jq -r '.rest_ui_url.value'
```

| Output | Meaning |
|---|---|
| `setup` | the three setup options, as applied |
| `manager_public_ip` | Elastic IP of the VM (null when `private`) |
| `manager_private_ip` | VPC address of the VM |
| `rest_ui_url` | `http://<ip>:20900`, REST + UI (plain HTTP); the private IP when `private` |
| `flightsql_endpoint` | `<ip>:31338`, Arrow FlightSQL (TLS) |
| `rds_host` | RDS endpoint (private; reach via the box/tunnel); null when `postgres_mode = "local"` |
| `ducklake_storage` | `s3` or `local` |
| `ducklake_bucket` | S3 bucket (null when `local`) |
| `data_volume_id` | EBS data volume (null when neither local mode is used) |
| `s3_logs_bucket` | S3 server access log bucket; empty unless `ducklake_storage = "s3"` and `s3_access_logging = true` |
| `admin_password` | sensitive: the tfvars value, echoed for scripts |

## Endpoints — which address do clients point at?

In `network_mode = "public"` the **Elastic IP is the stable anchor**: it survives
instance stop/start, resize, and replacement, and only `terraform destroy` releases
it. So the address you publish stays valid for the life of the deployment. In
`private` mode clients use `manager_private_ip`, which changes when the instance
is replaced.

- **Operator:** read it once with `terraform output -raw flightsql_endpoint` /
  `rest_ui_url` and share the **UI URL** with users.
- **End users:** open the UI, go to their **pool → "Client connection"** tab — the UI
  generates a ready JDBC / ADBC / ODBC connection string with `host:port`, `tenant`,
  `pool`, and TLS flags pre-filled. They copy/paste it; they never hand-type an IP.

For a production, user-facing setup, put a **DNS name** in front of the EIP (e.g. a
Route 53 A record `qod.example.com → <eip>`): a memorable, stable hostname that also
lets you attach a real TLS cert (instead of the self-signed default) and that
auto-re-points if the EIP ever changes. (Not wired by default — ask if you want the
optional `dns_zone_id` / `dns_name` variables added.)

---

## Inspecting the data

There are three layers, each viewed differently. **Table rows live as parquet
(on S3 or the local data volume); PostgreSQL holds only the DuckLake catalog
metadata.**

### 1. Query the data (TPC-H tables) — FlightSQL on `:31338`

The manager serves SQL over the Arrow FlightSQL edge. Connect any FlightSQL
client with TLS verification **disabled** (self-signed cert) and the admin
credentials, then query the loaded tables:

```sql
SELECT count(*)      FROM acme_tpch.tpch1.lineitem;
SELECT * FROM acme_tpch.tpch1.orders LIMIT 100;
-- TPC-DS (if load_tpcds_scale > 0): globex_tpcds.tpcds1.*
```

Clients: Python `adbc_driver_flightsql` (`grpc+tls://<IP>:31338`), a JDBC
Arrow-FlightSQL driver / DBeaver, or DuckDB's FlightSQL client. The admin UI at
`http://<IP>:20900/ui/` is mainly for tenants/pools/ACL.

### 2. The DuckLake catalog (PostgreSQL metadata)

RDS is **not publicly accessible** (locked to the EC2 security group), so reach
it through the box — either run `psql` on the instance, or open an SSH tunnel
and use a local GUI:

```bash
IP=$(terraform output -raw manager_public_ip)
RDS=$(terraform output -raw rds_host)

# (a) psql directly on the box (postgresql-client is preinstalled):
ssh -i ~/.ssh/qod-aws ubuntu@"$IP"
sudo grep QOD_PG_PASSWORD /etc/quack-on-demand.env        # the generated password
psql -h "$RDS" -U qodadmin -d acme_tpch                   # per-tenant catalog DB

# (b) tunnel from your laptop, then point DBeaver/psql at localhost:5432:
ssh -i ~/.ssh/qod-aws -L 5432:"$RDS":5432 ubuntu@"$IP"
psql -h localhost -U qodadmin -d acme_tpch
```

With `postgres_mode = "local"` PostgreSQL runs on the box itself, on
`127.0.0.1:5432`, user `qod`:

```bash
ssh -i ~/.ssh/qod-aws ubuntu@"$IP"
sudo grep QOD_PG_PASSWORD /etc/quack-on-demand.env
psql -h 127.0.0.1 -U qod -d acme_tpch
```

Databases: `qod` (control plane — `qodstate_*` tables), and one per tenant-db
(`acme_tpch`, `globex_tpcds`) holding the DuckLake catalog (`__ducklake_*`:
file lists, snapshots, per-column stats). The rows themselves are in parquet,
not here.

### 3. The parquet files

On the box, with `ducklake_storage = "local"`:

```bash
ssh -i ~/.ssh/qod-aws ubuntu@"$IP"
sudo ls -lhR /srv/qod-data/ducklake/        # data files
```

(With `ducklake_storage = "s3"` the files are in `s3://<ducklake_bucket>/`:
`qod/` for databases created through QoD, `acme_tpch/` and `globex_tpcds/` for
the seeded datasets.)

---

## Convenience: an SSH config alias

So you can run `ssh qod-aws` instead of the full `-i … ubuntu@…`:

```bash
cat >> ~/.ssh/config <<EOF

Host qod-aws
  HostName $(terraform output -raw manager_public_ip)
  User ubuntu
  IdentityFile ~/.ssh/qod-aws
EOF

ssh qod-aws sudo systemctl status quack-on-demand
```

---

## Day-2 operations

```bash
# restart the manager
ssh -i ~/.ssh/qod-aws ubuntu@"$IP" 'sudo systemctl restart quack-on-demand'

# tail the manager's logs live
ssh -i ~/.ssh/qod-aws ubuntu@"$IP" 'sudo journalctl CONTAINER_NAME=qod-manager -f'

# first-boot loader progress (one container per dataset)
ssh -i ~/.ssh/qod-aws ubuntu@"$IP" 'sudo journalctl CONTAINER_NAME=qod-load-acme_tpch -f'

# local PostgreSQL (postgres_mode = "local")
ssh -i ~/.ssh/qod-aws ubuntu@"$IP" 'sudo systemctl status qod-postgres'

# inspect the rendered env (root-only, 0600)
ssh -i ~/.ssh/qod-aws ubuntu@"$IP" 'sudo cat /etc/quack-on-demand.env'

# upgrade in place, no instance replacement: the unit pulls the new tag once
ssh -i ~/.ssh/qod-aws ubuntu@"$IP" "sudo sed -i 's/^QOD_VERSION=.*/QOD_VERSION=<new>/' /etc/quack-on-demand.env && sudo systemctl restart quack-on-demand"
```

Set the same `qod_version` in `terraform.tfvars` too: a later replacement runs
whatever tag Terraform renders into user-data, and changing `qod_version` there
is itself a replacement (below).

> Changing `qod_version`, `ssh_public_key`, or anything in the cloud-init template
> changes the instance's `user_data`, which forces an EC2 **replacement** on
> `apply`. The EIP (public mode) is retained, so the public IP is stable across
> replacements, and so is the EBS data volume, which the new instance mounts as is.

## Teardown

```bash
terraform destroy      # type "yes"
```

Removes everything including the RDS instance. The S3 bucket is only removed
when it is empty (it is not `force_destroy`): empty it first with
`aws s3 rm s3://$(terraform output -raw ducklake_bucket) --recursive` or the
destroy stops on `BucketNotEmpty`. `db_skip_final_snapshot`
defaults to `true`, so **RDS is dropped with no snapshot** — fine for a dev box. Set
`db_skip_final_snapshot = false` to retain a final snapshot before any production use.
The EBS data volume (local DuckLake data and/or local PostgreSQL) is destroyed
too, with no snapshot: snapshot it first (`aws ec2 create-snapshot --volume-id
$(terraform output -raw data_volume_id)`) if you need the data.

---

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `curl … :20900/health` connection refused | Bootstrap not finished — re-run Step 5 (`cloud-init status --wait`), then check `journalctl -u quack-on-demand`. |
| Used `https://…:20900` and it hangs/fails | REST/UI is **plain HTTP**. Use `http://`. Only FlightSQL (:31338) is TLS. |
| SSH `Connection timed out` | Your public IP changed (dynamic ISP). Re-run Step 2, update `operator_cidr`, `terraform apply`. |
| SSH `Permission denied (publickey)` | Wrong key or user. User is `ubuntu`; key is `~/.ssh/qod-aws` (`-i`). Confirm `ssh_public_key` in tfvars matches `~/.ssh/qod-aws.pub`. |
| `apply` fails: no valid credential sources | AWS creds not set. `aws sts get-caller-identity`; set env vars / `AWS_PROFILE` / `aws_profile`. |
| Unit fails at `qod-image-pull` | The instance cannot reach Docker Hub. In `private` mode check the NAT gateway route; `sudo journalctl -u quack-on-demand` shows the pull error. |
| Boot stops at "data volume ... not attached after 600s" | The EBS attachment did not complete. `terraform apply` again (it retries the attachment), then rebuild with `terraform apply -replace=module.instance.aws_instance.manager`. |
| `apply` fails: AMI not found | The region has no matching Canonical Ubuntu 22.04 amd64 AMI — unlikely in standard regions. Check `region`. |
| Manager up but FlightSQL query fails on S3 | Check the IAM access key reached the env (`sudo cat /etc/quack-on-demand.env` → `QOD_S3_*`), and the bucket exists (`terraform output -raw ducklake_bucket`). |

## Setup options

### `ducklake_storage`

| Value | Where parquet lives | Durability |
|---|---|---|
| `s3` (default) | A dedicated S3 bucket, reached through the free S3 gateway endpoint | Durable |
| `local` | The persistent EBS volume at `/srv/qod-data/ducklake` | Survives reboot, stop/start and instance replacement; destroyed by `terraform destroy` |

There used to be an `nvme` value that put DuckLake data on ephemeral
instance-store NVMe. It is gone: instance-store is now only ever scratch.
`local` replaces it with a persistent volume.

**Instance-store NVMe is scratch only.** When the instance type has it
(`r6id.*`, `i4i.*`, `i3.*`, `*d`), the bootstrap RAID0s the drives, mounts
them at `/mnt/nvme` and puts DuckDB's temp/spill (`TEMP_DIR`) and the
spawned-node spill there. Without it, spill goes to the root disk.

| Instance type | vCPU | RAM | Local NVMe | Rough fit |
|---|---|---|---|---|
| `r6id.2xlarge` | 8 | 64 GB | ~474 GB | TPC-H SF≈100 |
| `r6id.8xlarge` | 32 | 256 GB | ~1.7 TB | TPC-H SF≈1000 |
| `i4i.8xlarge` | 32 | 256 GB | ~7.5 TB | SF≈1000 with lots of spill headroom |

### `postgres_mode`

`managed` (default) creates RDS PostgreSQL 16. `local` creates no RDS: a
`postgres:16.16` container (`local_postgres_image`) runs as the
`qod-postgres` systemd unit, listens on `127.0.0.1:5432` only, and keeps its
data on the EBS volume at `/srv/qod-data/postgres`. Nothing backs it up:
snapshot the EBS volume if the catalog matters. It shares the instance's RAM
with the manager and the nodes.

### `network_mode`

`public` (default) is the original layout: public subnet, Elastic IP, SSH
from `operator_cidr`, FlightSQL from `flightsql_allowed_cidrs` (none by
default), REST/UI from `operator_cidr` only when `rest_ui_public = true`.

`private` puts the instance (and RDS) in private subnets, with no public IP.
Egress (image pulls, apt, S3) goes through a NAT gateway, which costs about
USD 35 a month plus per-GB processing; S3 traffic skips it through the
gateway endpoint. SSH, REST/UI and FlightSQL accept the VPC CIDR plus
`private_access_cidrs` (your VPN or peered ranges). Clients use
`manager_private_ip`.

## First-boot seeding (`nuke_on_first_boot`, `demo_profile`, `load_tpch_scale`, `load_tpcds_scale`)

TPC-H and TPC-DS are **independent and optional**:

- `load_tpch_scale = N` (>0) loads TPC-H into `acme/acme_tpch` at scale factor `N`.
- `load_tpcds_scale = N` (>0) loads TPC-DS into `globex/globex_tpcds` at scale factor `N`.
- `0` (the default) skips that benchmark; set either, both, or neither.

`demo_profile` picks which bundled bootstrap manifest the seed imports
(`QOD_BOOTSTRAP_YAML=classpath:bootstrap-demo[-minimal].yaml` on the first
manager start). The default `"full"` creates tenants `acme` (pools `bi` +
`etl`) and `globex`, 2 nodes per pool — 4 of those 6 nodes sit idle unless you
drive them. `"minimal"` creates tenant `acme` only, one pool `bi` with a single
dual node; use it for benchmark boxes so no idle pools compete for RAM and
page cache. `"minimal"` has no `globex` tenant, so keep `load_tpcds_scale = 0`
with it (the bootstrap skips the TPC-DS load otherwise).

Each loader is the image's `load-tpch-dbgen.sh` / `load-tpcds-dbgen.sh` in a
one-shot container (`qod-load-acme_tpch`, `qod-load-globex_tpcds`) started
next to the manager.

Seeding runs on the **first boot only**: a marker file prevents re-seeding on
systemd restarts. `nuke_on_first_boot = true` wipes state first (drops the
`qod`, `acme_tpch` and `globex_tpcds` databases and, with local storage, the
local DuckLake data). Without a data volume the marker is
`/var/lib/quack-on-demand/.first-boot-done` on the root disk, so a `terraform
apply` that replaces the instance re-seeds (and re-nukes). With a data volume
the marker is `/srv/qod-data/.first-boot-done`, on the volume, so an instance
replacement keeps the data and does not re-run NUKE.

The seeder uses DuckDB's built-in `dbgen()`/`dsdgen()` (no external CSV files);
at SF ≥ 10 it spills to `TEMP_DIR`, which is on the NVMe mount when there is
one, so size the instance's NVMe for spill headroom.

## Notes

- **Security:** in `public` mode SSH is restricted to `operator_cidr`, FlightSQL
  (31338) to `flightsql_allowed_cidrs` (empty by default) and REST/UI (20900,
  plain HTTP) to `operator_cidr` when `rest_ui_public = true`; otherwise reach
  it through an SSH tunnel. The instance requires IMDSv2, and an nftables rule
  keeps the metadata service (which serves the user data and its secrets) to
  root. RDS is never publicly accessible (reachable only from the EC2
  security group); local PostgreSQL listens on 127.0.0.1 only. Docker runs with
  `iptables: false` and no bridge network, so it publishes nothing on its own.
- **TLS:** REST/UI on :20900 is plain HTTP. Only the FlightSQL edge on :31338 carries
  TLS (self-signed by default; clients must disable cert verification). Mounting a
  CA-signed cert is a follow-up.
- **State:** Terraform state is local (`terraform.tfstate`) and gitignored. Do not
  commit it; it contains generated secrets. Migrate to a remote backend (S3 +
  DynamoDB) for team use.
- **Single node:** one manager container; no HA/autoscaling by design.