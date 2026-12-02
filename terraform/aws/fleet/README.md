# quack-on-demand on AWS: fleet deployment

A QoD fleet on EC2: `worker_count` VMs that each run a QoD fleet worker (one
Quack node), and `manager_count` QoD managers (at least 2) running active-active
on the first VMs, behind one Network Load Balancer. The catalog lives in RDS
PostgreSQL 16, the DuckLake data in a dedicated S3 bucket. Everything runs as
the pinned `starlakeai/quack-on-demand` Docker image under systemd, on the host
network. The VMs have no public IPs.

Modules: [`../modules/`](../modules/) (`network`, `rds`, `s3`, plus the
fleet-only `fleet-security`, `fleet-nlb`, `fleet-vm`).

## Architecture

Clients reach the managers through the Network Load Balancer on 31338 and
9494, from `flightsql_allowed_cidrs` only. The operator reaches SSH on VM 0,
and 20900 with `rest_ui_public`, from `operator_cidr`. Every VM runs a
worker with one quack node, which heartbeats to a live manager through its
local HAProxy. The managers share the RDS catalog and pass the bucket key to
the nodes; logs stay in journald on each VM.

```mermaid
flowchart LR
  client(["Clients"])
  operator(["Operator"])
  subgraph vpc["VPC 10.42.0.0/16"]
    subgraph pub["Public subnets, 2 AZs"]
      nlb["Network Load Balancer<br/>internal, in the private subnets,<br/>when network_mode = private"]
      nat["NAT gateway"]
    end
    igw["Internet gateway"]
    s3ep["S3 gateway endpoint"]
    subgraph priv["Private subnets, 2 AZs"]
      subgraph vms["EC2 fleet VMs, worker_count = 3, no public IP<br/>10.42.2.10, 10.42.3.11, 10.42.2.12"]
        mgr["qod-manager x2, HA<br/>VMs 0 and 1, manager_count"]
        w["qod-worker on every VM<br/>one Quack node each"]
        hp["qod-haproxy on every VM<br/>127.0.0.1:20990"]
        logs["journald on each VM<br/>container logs"]
      end
      rds[("RDS PostgreSQL 16<br/>control plane + catalogs")]
    end
  end
  s3[("S3 bucket<br/>DuckLake data")]
  key["IAM user access key<br/>scoped to the bucket"]

  client -->|"31338 Flight SQL, 9494 Quack TLS<br/>flightsql_allowed_cidrs"| nlb
  operator -->|"22 SSH to VM 0, operator_cidr<br/>20900 with rest_ui_public"| nlb
  nlb -->|"health: GET /health"| mgr
  w -->|"heartbeats"| hp
  hp -->|"20900 to a live manager"| mgr
  mgr -->|"21900 node calls"| w
  mgr -->|"5432"| rds
  w -->|"5432"| rds
  w -->|"S3 API"| s3ep
  s3ep --> s3
  key -.->|"static key in managers' env,<br/>sent with node assignments"| mgr
  mgr -.->|"logs"| logs
  w -->|"egress"| nat
  nat --> igw
```

## Topology

```
          clients (flightsql_allowed_cidrs)      operator (operator_cidr)
                 |  31338 FlightSQL, 9494 quack:     |  22 SSH (to manager 0)
                 v                                   v
        +--------------------------------------------------+
        | Network Load Balancer (public, or internal when   |
        | network_mode = "private"); health: GET /health     |
        +--------------------------------------------------+
                 |                 |
   private subnets (2 AZs), NAT gateway for egress, S3 gateway endpoint
   +----------------------+ +----------------------+ +------------------+
   | VM 0  10.42.2.10     | | VM 1  10.42.3.11     | | VM 2  10.42.2.12 |
   | qod-manager          | | qod-manager          | |                  |
   | qod-worker  (node)   | | qod-worker  (node)   | | qod-worker (node)|
   | qod-haproxy          | | qod-haproxy          | | qod-haproxy      |
   +----------------------+ +----------------------+ +------------------+
                 |                 |                     |
         RDS PostgreSQL 16 (private)          S3 bucket (DuckLake data)
```

- **Managers** run in fleet runtime with HA on (`QOD_RUNTIME_TYPE=fleet`,
  `QOD_HA_ENABLED=true`). They share the control plane in PostgreSQL and elect
  a leader there; any manager serves any client. Each one is called back by
  the nodes on its own private address (`QOD_INTERNAL_URL=http://<vm ip>:20901`).
- **Workers** run `qod fleet join` (the image's `worker` role) and host one
  node each. They hold no database or storage credentials: the manager sends
  them with each assignment. Joins are approved only from the private subnets.
- **HAProxy** on every VM (`127.0.0.1:20990`) health-checks every manager's
  `GET /health` and forwards the worker's heartbeats to a live one, so losing a
  manager never strands a worker.
- **VM addresses are fixed**: VM `i` is host `10 + i` of private subnet `i % 2`,
  so every VM's cloud-init already knows every manager.

## Variables

| Variable | Default | Meaning |
| --- | --- | --- |
| `worker_count` | `3` | Fleet VMs; every one runs a worker |
| `manager_count` | `2` | Managers, on VMs `0 .. manager_count-1`; at least 2, at most `worker_count` |
| `instance_type` | `m6i.xlarge` | Size of every VM (4 vCPU, 16 GiB) |
| `network_mode` | `public` | `public`: internet-facing NLB. `private`: internal NLB. VMs are private either way |
| `operator_cidr` | (required) | SSH (NLB port 22 to manager 0) and, with `rest_ui_public`, REST/UI |
| `flightsql_allowed_cidrs` | `[]` | Who reaches 31338 and 9494. Empty: nobody |
| `rest_ui_public` | `false` | Add a 20900 listener open to `operator_cidr` |
| `db_instance_class` | `db.t3.medium` | RDS size; about 400 connections |
| `qod_version` | `0.14.2` | Image tag on every VM; exact versions only |
| `haproxy_image` | `haproxy:3.0.31` | Heartbeat proxy image; exact versions only |
| `duckdb_memory_fraction` | `0.5` | Node `memory_limit` as a fraction of VM RAM |
| `admin_password` | (required) | 12+ characters, never a default |
| `tls_mode` | `self-signed` | One Terraform-generated certificate on every manager; or `provided` with `tls_cert_pem` / `tls_key_pem` |

## Usage

AWS credentials come from the usual chain (environment, SSO profile via
`aws_profile`, ...).

```bash
cd terraform/aws/fleet
cp terraform.tfvars.example terraform.tfvars   # operator_cidr, ssh_public_key, admin_password, flightsql_allowed_cidrs
terraform init
terraform apply
```

RDS is the long pole. Then wait for every VM, through manager 0:

```bash
LB=$(terraform output -raw lb_address)
ssh ubuntu@"$LB" 'sudo cloud-init status --wait && systemctl is-active quack-on-demand qod-worker qod-haproxy'
for ip in $(terraform output -json worker_ips | jq -r '.[]'); do
  ssh -J ubuntu@"$LB" ubuntu@"$ip" 'sudo cloud-init status --wait; systemctl is-active qod-worker qod-haproxy'
done
```

In `network_mode = "private"` the NLB is internal: run the same commands from a
host inside the VPC or reached through a VPN or peering.

On manager 0, sign in once inside the manager container, then list the fleet
servers:

```bash
ssh -t ubuntu@"$LB"      # manager 0
sudo docker exec -it qod-manager qod login --url http://127.0.0.1:20900   # user admin, password = admin_password
sudo docker exec qod-manager qod fleet servers
```

Every worker should be listed as reachable. Clients connect to
`terraform output -raw flightsql_endpoint` (TLS; self-signed unless
`tls_mode = "provided"`) or `terraform output -raw duckdb_endpoint`.

**DuckDB** (`quack:` on 9494) speaks TLS with the managers' certificate, and
DuckDB verifies it, so a self-signed one (the default) must be pinned. With
`tls_mode = "self-signed"` Terraform generates one certificate for every
manager, so a single fingerprint fits whichever manager the load balancer
picks:

```bash
terraform output -raw tls_cert_pem | openssl x509 -noout -fingerprint -sha256 | cut -d= -f2
```

```sql
ATTACH 'quack:<lb address>' AS qod (TYPE quack,
  TOKEN 'tenant=acme&pool=bi&user=admin&password=<password>&superuser=true',
  SSL_FINGERPRINT '<fingerprint>');
```

A certificate from `tls_mode = "provided"` that names the load balancer
address verifies without a pin. The token takes a user and password;
personal access tokens are not accepted on this wire.

**First use.** QoD 0.14 has no static API key (a `QOD_API_KEY` is ignored):
sign in as `admin` with your `admin_password`, and give scripts a personal
access token (`qod auth pat create`). A fresh install has no tenant, and
FlightSQL refuses queries until a tenant, a database and a pool exist. Create
them with the `qod` CLI shipped in the manager container, on manager 0:

```bash
sudo docker exec -it qod-manager qod login --url http://127.0.0.1:20900          # user admin
sudo docker exec -it qod-manager qod tenant create acme --display-name Acme
sudo docker exec -it qod-manager qod database create --tenant acme --name lake   # database acme_lake
sudo docker exec -it qod-manager qod pool create --tenant acme --db acme_lake --pool bi --size 1 --dual 1
```

Then connect a FlightSQL client with the `tenant` (`acme`) and `pool` (`bi`)
headers, or `qod login --url <REST URL>` and
`qod sql --tenant acme --pool bi --superuser "SELECT 42"` from your workstation
(`qod sql` takes the FlightSQL host from the login URL: tunnel 31338 too when
REST goes through a tunnel).

**Secrets** are never Terraform outputs. Read them on a manager VM:
`sudo cat /etc/quack-on-demand.env` (`QOD_ADMIN_PASSWORD`, `QOD_S3_*`,
`QOD_PG_PASSWORD`, `QOD_FLEET_JOIN_TOKEN`).
Worker-only VMs hold only the join token.

**Inside the fleet** traffic is plain HTTP: heartbeats (which carry the join
token), node assignments (which carry the PostgreSQL and storage credentials)
and the managers' calls to the nodes. QoD's fleet mode works that way and
needs a private network between managers and servers. Here the fleet ports
are open only to the VPC: keep other machines off it.

## Scaling

Raise `worker_count` and apply: the new VMs boot and join. Lowering it destroys
the highest-numbered VMs without draining them first: the nodes they hosted are
reassigned after the fleet's heartbeat timeout, and the sessions on them fail.
`manager_count`, like everything else rendered into the VMs' scripts, reaches a
VM only when that VM is replaced (see Upgrade): after changing it, rebuild the
VMs whose role changed, then the others one at a time so their heartbeat
proxies list the new managers. Until it is rebuilt, a VM that stopped being a
manager still runs one and holds its secrets.

## Upgrade

Set the new `qod_version` in `terraform.tfvars` and
apply: nothing restarts, because an apply never replaces a fleet VM for a
changed script (the VMs ignore it). Then roll the VMs one at a time, managers
first, so at least one manager stays up. Drain each VM's server first
(`qod fleet drain <name>`) so its node moves before the VM goes, and undrain it
(`qod fleet undrain <name>`) once `qod fleet servers` shows it back. Per VM,
either:

- rebuild it: `terraform apply -replace='module.vms.aws_instance.vm[<i>]'`, a
  fresh VM with the new script and the newest Ubuntu image; or
- upgrade in place: set `QOD_VERSION=<new>` in `/etc/qod/worker.env` (every VM)
  and `/etc/quack-on-demand.env` (managers), then `sudo systemctl restart
  qod-worker` (and `quack-on-demand` on managers; worker-only VMs have no
  manager unit). Each unit pulls the new tag once.

Either way `terraform.tfvars` and the VMs agree, so a later rebuild keeps the
version.

## Logs

`sudo journalctl CONTAINER_NAME=qod-manager -f`, `CONTAINER_NAME=qod-worker`,
`CONTAINER_NAME=qod-haproxy` for the containers; `sudo journalctl -u
quack-on-demand` (or `-u qod-worker`) for the units themselves (preflight,
database wait, image pull).

## Teardown

```bash
aws s3 rm "s3://$(terraform output -raw ducklake_bucket)" --recursive   # the bucket is not force_destroy
terraform destroy
```

RDS drops with no final snapshot by default (`db_skip_final_snapshot = true`).

## Status

`terraform validate` and `terraform test` (9 runs against mock providers:
topology, network modes, listeners, guards) pass, and the cloud-init renders
for manager and worker-only VMs pass `bash -n` and shellcheck. No real
`terraform apply` has been run: the NLB health checks against `/health`, the
fleet joins through HAProxy, HA failover between the managers and the IMDS
lockdown on Ubuntu 24.04 are only proven by one.
