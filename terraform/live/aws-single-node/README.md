# quack-on-demand — single-node on AWS

Provisions **one EC2 instance** that runs the quack-on-demand manager jar
(`LocalQuackBackend` — quack nodes run as on-box child processes), backed by a
managed **RDS PostgreSQL** (DuckLake catalog + `qodstate_*` control plane) and an
**S3** bucket (DuckLake data). The jar is downloaded from the app repo's GitHub
releases on first boot (sha256-verified); nothing is built on the box.

## What gets created

| Module | Resources |
|---|---|
| `network` | VPC `10.42.0.0/16`, 2 public subnets (2 AZs — RDS needs ≥2), internet gateway, route table |
| `security` | EC2 SG (22 from your IP, 20900, 31338) + RDS SG (5432 from the EC2 SG only) |
| `rds` | RDS PostgreSQL 16 (`db.t3.medium`), database `qod`, private, generated master password |
| `s3` | DuckLake bucket (public access blocked, encrypted) + scoped IAM user + access key |
| `instance` | EC2 (`t3.large`, Ubuntu 22.04) + Elastic IP + cloud-init bootstrap |

~19 resources total.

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
operator_cidr  = "78.193.32.254/32"
ssh_public_key = "ssh-ed25519 AAAA... qod-aws"

# Optional overrides (defaults shown):
# aws_profile       = "my-profile"   # if you use a named AWS profile
# instance_type     = "t3.large"
# db_instance_class = "db.t3.medium"
# qod_version       = "0.6.0"         # quack-on-demand GitHub release (or "latest")
```

> `terraform.tfvars` holds your IP + public key and is **gitignored** — it is never committed.

### Benchmark profile

`terraform.tfvars.bench.example` is the iso-resource benchmark profile
(i4i.16xlarge, DuckLake on S3, access logging on, eu-west-3). It pairs with
the EKS root's 4x i4i.4xlarge fleet; the harness lives in the qod-bench repo.

## Step 4 — Init, plan, apply

```bash
terraform init        # downloads aws + random providers
terraform plan        # review (~19 resources to add)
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

First boot takes a few minutes: apt installs Java 21 + the postgres client, the app
repo is cloned, the manager jar is downloaded from GitHub releases (sha256-verified)
into `distrib/`, then `run-jar.sh` self-installs the DuckDB CLI + `libduckdb`
(ABI-matched to the manager) and runs Liquibase.

## Step 6 — Verify the service

```bash
# is the systemd unit up?
ssh -i ~/.ssh/qod-aws ubuntu@"$IP" 'sudo systemctl is-active quack-on-demand'   # -> active

# boot logs (jar download, Liquibase, "REST" + "FlightSQL edge" listeners)
ssh -i ~/.ssh/qod-aws ubuntu@"$IP" 'sudo journalctl -u quack-on-demand --no-pager | tail -40'

# health check — REST/UI is plain HTTP (NOT https)
curl http://"$IP":20900/health        # -> OK
```

## Step 7 — Log in

```bash
terraform output -raw admin_password   # admin password
terraform output -raw api_key          # static X-API-Key for /api/* (generated)
```

Admin credentials are set by the `admin_username` (default `admin@localhost.local,admin`)
and `admin_password` (default `admin`; set to `""` to auto-generate) variables.

- **UI:** open `http://<IP>:20900/ui/` in a browser. Log in as `admin` (or
  `admin@localhost.local`) with the password above.
- **FlightSQL:** connect a client to `<IP>:31338` over TLS with verification
  **disabled** (the edge cert is self-signed). Authenticate with the admin
  credentials plus the gRPC headers `tenant`, `pool`, and (for the system-realm
  `admin` user) `superuser=true`. A `SELECT 1` proves the manager spawned a quack
  node and routed through it.

---

## Outputs

All connection details are Terraform outputs. Run these from this directory
(`terraform/live/aws-single-node/`):

```bash
terraform output                       # all outputs (sensitive ones show as <sensitive>)
terraform output -raw flightsql_endpoint   # e.g. 52.16.46.107:31338  (unquoted, script-friendly)
terraform output -raw admin_password       # reveal a sensitive value
terraform output -json                 # everything incl. secrets, e.g.:
terraform output -json | jq -r '.rest_ui_url.value'
```

| Output | Meaning |
|---|---|
| `manager_public_ip` | Elastic IP of the VM |
| `rest_ui_url` | `http://<ip>:20900` — REST + UI (plain HTTP) |
| `flightsql_endpoint` | `<ip>:31338` — Arrow FlightSQL (TLS) |
| `rds_host` | RDS endpoint (private; reach via the box/tunnel) |
| `ducklake_storage` | `nvme` or `s3` |
| `ducklake_bucket` | S3 bucket (null when `nvme`) |
| `admin_password`, `api_key` | sensitive |

## Endpoints — which address do clients point at?

The **Elastic IP is the stable anchor**: it survives instance stop/start, resize, and
replacement — only `terraform destroy` releases it. So the address you publish stays
valid for the life of the deployment.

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
(on NVMe or S3); PostgreSQL holds only the DuckLake catalog metadata.**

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

Databases: `qod` (control plane — `qodstate_*` tables), and one per tenant-db
(`acme_tpch`, `globex_tpcds`) holding the DuckLake catalog (`__ducklake_*`:
file lists, snapshots, per-column stats). The rows themselves are in parquet,
not here.

### 3. The parquet files

On the box, with `ducklake_storage = "nvme"`:

```bash
ssh -i ~/.ssh/qod-aws ubuntu@"$IP"
ls -lhR /mnt/nvme/ducklake/        # data files
duckdb -c "SELECT * FROM read_parquet('/mnt/nvme/ducklake/**/*.parquet') LIMIT 5;"
```

(With `ducklake_storage = "s3"` the files are under `s3://<ducklake_bucket>/qod`.)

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

# tail logs live
ssh -i ~/.ssh/qod-aws ubuntu@"$IP" 'sudo journalctl -u quack-on-demand -f'

# inspect the rendered env (root-only, 0600)
ssh -i ~/.ssh/qod-aws ubuntu@"$IP" 'sudo cat /etc/quack-on-demand.env'

# bump the jar version: edit qod_version in terraform.tfvars, then
terraform apply        # re-renders user-data; replaces the instance
```

> Changing `qod_version`, `ssh_public_key`, or anything in the cloud-init template
> changes the instance's `user_data`, which forces an EC2 **replacement** on
> `apply`. The EIP is retained, so the public IP is stable across replacements.

## Teardown

```bash
terraform destroy      # type "yes"
```

Removes everything including the S3 bucket and RDS instance. `db_skip_final_snapshot`
defaults to `true`, so **RDS is dropped with no snapshot** — fine for a dev box. Set
`db_skip_final_snapshot = false` to retain a final snapshot before any production use.
(NVMe DuckLake data is always discarded — it's instance-store/ephemeral by design.)

---

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `curl … :20900/health` connection refused | Bootstrap not finished — re-run Step 5 (`cloud-init status --wait`), then check `journalctl -u quack-on-demand`. |
| Used `https://…:20900` and it hangs/fails | REST/UI is **plain HTTP**. Use `http://`. Only FlightSQL (:31338) is TLS. |
| SSH `Connection timed out` | Your public IP changed (dynamic ISP). Re-run Step 2, update `operator_cidr`, `terraform apply`. |
| SSH `Permission denied (publickey)` | Wrong key or user. User is `ubuntu`; key is `~/.ssh/qod-aws` (`-i`). Confirm `ssh_public_key` in tfvars matches `~/.ssh/qod-aws.pub`. |
| `apply` fails: no valid credential sources | AWS creds not set. `aws sts get-caller-identity`; set env vars / `AWS_PROFILE` / `aws_profile`. |
| `apply` fails: AMI not found | The region has no matching Canonical Ubuntu 22.04 amd64 AMI — unlikely in standard regions. Check `region`. |
| Manager up but FlightSQL query fails on S3 | Check the IAM access key reached the env (`sudo cat /etc/quack-on-demand.env` → `QOD_S3_*`), and the bucket exists (`terraform output -raw ducklake_bucket`). |

## Storage backend (`ducklake_storage`)

DuckLake parquet data can live in one of two places, selected by the
`ducklake_storage` variable:

| Value | Where parquet lives | Durability | Use for |
|---|---|---|---|
| `nvme` (default) | Local **instance-store NVMe** (or root disk if the instance has none) | **Ephemeral** — lost on stop / terminate / `apply` replacement | Load-and-destroy performance / stress tests where S3 network latency would skew results |
| `s3` | A managed S3 bucket | Durable | Keeping the dataset around |

With `nvme`, no S3 bucket or IAM user is created, and the bootstrap also puts
DuckDB's temp/spill (`TEMP_DIR`), the spawned-node spill (`./.tmp`), and the jar
cache on the same NVMe mount.

**NVMe is only fast/large if the instance type provides instance-store.** On a
type without it (e.g. the default `t3.large`) `nvme` silently falls back to the
root disk. Pick an instance-store type for real NVMe:

| Instance type | vCPU | RAM | Local NVMe | Rough fit |
|---|---|---|---|---|
| `r6id.2xlarge` | 8 | 64 GB | ~474 GB | TPC-H SF≈100 |
| `r6id.8xlarge` | 32 | 256 GB | ~1.7 TB | TPC-H SF≈1000 |
| `i4i.8xlarge` | 32 | 256 GB | ~7.5 TB | SF≈1000 with lots of spill headroom |

The bootstrap auto-detects instance-store NVMe, RAID0s multiple drives, formats,
and mounts at `/mnt/nvme`. Reboots remount via `/etc/fstab` (instance-store
survives reboots); **stop/start wipes instance-store**, so treat such a box as
disposable.

## First-boot seeding (`nuke_on_first_boot`, `demo_profile`, `load_tpch_scale`, `load_tpcds_scale`)

TPC-H and TPC-DS are **independent and optional**:

- `load_tpch_scale = N` (>0) loads TPC-H into `acme/acme_tpch` at scale factor `N`.
- `load_tpcds_scale = N` (>0) loads TPC-DS into `globex/globex_tpcds` at scale factor `N`.
- `0` (the default) skips that benchmark; set either, both, or neither.

`demo_profile` picks which bundled bootstrap manifest the seed imports
(run-jar.sh `DEMO`). The default `"full"` creates tenants `acme` (pools `bi` +
`etl`) and `globex`, 2 nodes per pool — 4 of those 6 nodes sit idle unless you
drive them. `"minimal"` creates tenant `acme` only, one pool `bi` with a single
dual node; use it for benchmark boxes so no idle pools compete for RAM and
page cache. `"minimal"` has no `globex` tenant, so keep `load_tpcds_scale = 0`
with it (run-jar.sh warns and skips the TPC-DS load otherwise).

Seeding runs on the **first boot only** — a marker file at
`/var/lib/quack-on-demand/.first-boot-done` prevents re-seeding on systemd
restarts. `nuke_on_first_boot = true` wipes state first. A `terraform apply`
that replaces the instance starts fresh (no marker) and re-seeds.

The seeder uses DuckDB's built-in `dbgen()`/`dsdgen()` (no external CSV files);
at SF ≥ 10 it spills to `TEMP_DIR`, which is on the NVMe mount — so size the
instance's NVMe for the dataset **plus** spill headroom.

## Notes

- **Security:** SSH is restricted to `operator_cidr`; RDS is not publicly accessible
  (reachable only from the EC2 security group). Ports 20900 (HTTP) and 31338
  (FlightSQL/TLS) are open to `0.0.0.0/0` by design — front them with your own
  controls if exposing publicly.
- **TLS:** REST/UI on :20900 is plain HTTP. Only the FlightSQL edge on :31338 carries
  TLS (self-signed by default; clients must disable cert verification). Mounting a
  CA-signed cert is a follow-up.
- **State:** Terraform state is local (`terraform.tfstate`) and gitignored. Do not
  commit it; it contains generated secrets. Migrate to a remote backend (S3 +
  DynamoDB) for team use.
- **Single node:** one manager process; no HA/autoscaling by design.