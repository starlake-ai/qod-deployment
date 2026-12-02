# quack-on-demand fleet on OVHcloud

A QoD fleet on OVHcloud Public Cloud: `worker_count` identical VMs, each
running a QoD fleet worker (one query node), with QoD managers on the first
`manager_count` of them (at least 2, active-active, leader elected through
PostgreSQL). Everything runs as Docker containers under systemd on the host
network. The catalog lives in OVH managed PostgreSQL and the DuckLake data in
OVH Object Storage; the VMs hold no durable state.

## Architecture

Clients reach the Octavia load balancer on 31338 and 9494, from
`flightsql_allowed_cidrs` only. SSH to manager 0, and 20900 with
`rest_ui_public`, admit `operator_cidr` only. Every VM runs a worker that
heartbeats to the managers through a local HAProxy. The VMs have no public
IP and leave through the Public Cloud Gateway, S3 traffic included.

```mermaid
flowchart LR
  clients(["Clients<br/>flightsql_allowed_cidrs"])
  operator(["Operator<br/>operator_cidr"])
  subgraph ovh["OVHcloud Public Cloud project"]
    fip["Floating IP, Ext-Net<br/>(network_mode = public)"]
    subgraph vrack["Private network, vRack VLAN 143, 10.43.0.0/24"]
      lb["Octavia load balancer, VIP .5<br/>TCP listeners, allowed_cidrs"]
      subgraph mvms["Manager VMs .10, .11 (manager_count)"]
        mgr["qod-manager<br/>HA, leader via PostgreSQL"]
        mwk["qod-worker + qod-haproxy"]
      end
      subgraph wvms["Other VMs .12 and up (worker_count)"]
        hap["qod-haproxy<br/>127.0.0.1:20990"]
        wk["qod-worker<br/>one query node"]
      end
      pg[("OVH managed PostgreSQL 16<br/>catalog, no public endpoint")]
      gw["Public Cloud Gateway<br/>only egress, router of the floating IP"]
    end
    s3[("Object Storage bucket<br/>DuckLake data")]
    s3user["S3 user + static keys<br/>policy: this bucket only"]
  end
  disk["DuckDB spill on each VM<br/>local NVMe (i1) or root disk"]
  journal["journald on each VM<br/>container logs"]

  clients -->|"31338 Flight SQL<br/>9494 Quack TLS"| fip
  operator -->|"22 SSH to manager 0<br/>20900 if rest_ui_public"| fip
  fip --> lb
  lb -->|"31338, 9494, 20900, 22"| mgr
  wk -->|"heartbeat"| hap
  hap -->|"20900 REST, every manager"| mgr
  mwk -->|"heartbeat"| mgr
  mgr -->|"21900 node assignments"| wk
  mgr -->|"catalog, TLS"| pg
  wk -->|"catalog, TLS"| pg
  wk -->|"S3 HTTPS"| gw
  mgr --> gw
  gw --> s3
  wk --> disk
  s3user -.->|"keys in manager env,<br/>sent in node assignments"| mgr
  wk -.->|"logs"| journal
```

## Topology

```
                     clients / operator
                             |
               public: floating IP (Ext-Net)
                             |
              +--------------v---------------+
              | Public Cloud Load Balancer   |  .5
              | 31338 FlightSQL, 9494 DuckDB |  allowed_cidrs = flightsql_allowed_cidrs
              | 20900 REST (rest_ui_public)  |  allowed_cidrs = operator_cidr
              | 22 SSH -> manager 0         |  allowed_cidrs = operator_cidr
              +--------------+---------------+
                             |   private network (vRack), no public IPs
     +-----------------+-----+-----------+-------------------+
     v                 v                 v                   |
 VM 0  .10         VM 1  .11         VM 2  .12   ...         |
 qod-manager       qod-manager       qod-worker              |
 qod-worker        qod-worker        qod-haproxy             |
 qod-haproxy       qod-haproxy                               |
     |                 |                 |                   |
     +--------+--------+--------+--------+                   |
              |                 |                            |
   Managed PostgreSQL     Object Storage (S3)      Public Cloud Gateway
   (catalog, HA leader)   (DuckLake data)          (the only egress)
```

- **qod-manager** (managers only): the QoD manager in the fleet runtime with
  HA on (`QOD_RUNTIME_TYPE=fleet`, `QOD_HA_ENABLED=true`). Each replica has
  its own `QOD_INTERNAL_URL` (`http://<its ip>:20901`) for node callbacks.
- **qod-worker** (every VM): `qod fleet join` in the same image, holding only
  the join token. The manager sends PostgreSQL and storage settings in each
  node assignment. Only servers on the private subnet are auto-approved.
- **qod-haproxy** (every VM): `qod fleet join` heartbeats to one manager URL.
  HAProxy listens on `127.0.0.1:20990` and balances over every manager's REST
  port, health-checked on `GET /health`, so a worker keeps a live manager
  when one dies.

Addresses are fixed: `.5` the load balancer, `.10 + i` VM i, and DHCP hands
out `.100` and up (gateway, database nodes). Hence a `/24` or larger subnet
and at most 90 VMs.

## Variables

| Variable | Default | Meaning |
| --- | --- | --- |
| `worker_count` | 3 | VMs; every VM runs a worker (2 to 90) |
| `manager_count` | 2 | Managers on the first VMs; at least 2, at most `worker_count` |
| `network_mode` | `public` | `public`: floating IP on the load balancer; `private`: private VIP only. VMs never have public IPs |
| `flightsql_allowed_cidrs` | `[]` | Client ranges for 31338 and 9494; empty means no client listener |
| `operator_cidr` | required | SSH (port 22 to manager 0, another manager while it is down) and, with `rest_ui_public`, REST/UI |
| `rest_ui_public` | `false` | Adds the 20900 listener; otherwise use the SSH tunnel |
| `instance_flavor` | `b3-16` | Every VM (4 vCPU / 16 GB); `i1-*` adds local NVMe spill |
| `db_flavor` | `db1-15` | About 375 connections (OVH: about 100 per 4 GB); a fleet needs well over 100 |
| `lb_flavor` | `small` | Octavia flavor |
| `qod_version` / `haproxy_image` | `0.14.2` / `haproxy:3.0.31` | Exact tags only |
| `duckdb_memory_fraction` | 0.5 | Node memory_limit as a share of VM RAM (managers share their VM) |
| `name_prefix` / `vlan_id` | `qodfleet` / 143 | Differ from single-node so both can share a project |

## Usage

Credentials come from the environment: the OVH API (`OVH_ENDPOINT`,
`OVH_APPLICATION_KEY`, `OVH_APPLICATION_SECRET`, `OVH_CONSUMER_KEY`) and the
OpenRC file of a Public Cloud OpenStack user (`source openrc.sh`).

```bash
cd terraform/ovhcloud/fleet
cp terraform.tfvars.example terraform.tfvars   # service_name, operator_cidr, flightsql_allowed_cidrs, ssh_public_key, admin_password
terraform init
terraform apply
```

Managed PostgreSQL is the long pole. Then, through the load balancer's SSH
listener (manager 0) and jumps from there. The other managers are backup
members of that listener: while manager 0 is down, `ssh ubuntu@"$LB"` lands on
the next one, and ssh warns that the host key changed.

```bash
LB=$(terraform output -raw lb_address)
ssh ubuntu@"$LB" 'sudo cloud-init status --wait'                   # manager 0
for ip in $(terraform output -json worker_ips | jq -r '.[]'); do   # every VM
  ssh -J ubuntu@"$LB" ubuntu@"$ip" 'sudo cloud-init status --wait && systemctl is-active qod-haproxy qod-worker'
done
```

On manager 0, sign in once inside the manager container, then list the fleet
servers:

```bash
ssh -t ubuntu@"$LB"      # manager 0
sudo docker exec -it qod-manager qod login --url http://127.0.0.1:20900   # user admin, password = admin_password
sudo docker exec qod-manager qod fleet servers
```

`fleet servers` shows every VM as a server with its liveness. Clients use
`terraform output -raw flightsql_endpoint` (TLS, self-signed by default: skip
verification) or `duckdb_endpoint`. In private mode run all of this from a
host that reaches the private network.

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

**Secrets** are never Terraform outputs. They live in
`/etc/quack-on-demand.env` on the managers and the join token in
`/etc/qod/worker.env` on every VM (root only).

**Inside the fleet** traffic is plain HTTP: heartbeats (which carry the join
token), node assignments (which carry the PostgreSQL and storage credentials)
and the managers' calls to the nodes. QoD's fleet mode works that way and
needs a private network between managers and servers. Here the fleet ports
are open only to the private subnet: keep other machines off it.

**Scaling.** Raise `worker_count` and apply: the new VMs boot and join.
Lowering it destroys the highest-numbered VMs: their nodes stop with them, and
the managers reassign what they hosted. `manager_count`, like everything else
rendered into the VMs' scripts, reaches a VM only when that VM is replaced (see
Upgrade): after changing it, rebuild the VMs whose role changed, then the
others one at a time so their heartbeat proxies list the new managers. Until it
is rebuilt, a VM that stopped being a manager still runs one and holds its
secrets.

**Upgrade (rolling).** Set the new `qod_version` in `terraform.tfvars` and
apply: nothing restarts, because an apply never replaces a fleet VM for a
changed script (the VMs ignore it). Then roll the VMs one at a time, managers
first, so at least one manager stays up. Drain each VM's server first
(`qod fleet drain <name>`) so its node moves before the VM goes, and undrain it
(`qod fleet undrain <name>`) once `qod fleet servers` shows it back. Per VM,
either:

- rebuild it: `terraform apply
  -replace='module.vms.openstack_compute_instance_v2.vm[<i>]'`, a fresh VM with
  the new script and the newest Ubuntu image; or
- upgrade in place: set `QOD_VERSION=<new>` in `/etc/qod/worker.env` (every VM)
  and `/etc/quack-on-demand.env` (managers), then `sudo systemctl restart
  qod-worker` (and `quack-on-demand` on managers; worker-only VMs have no
  manager unit). Each unit pulls the new tag once.

Either way `terraform.tfvars` and the VMs agree, so a later rebuild keeps the
version.

**Logs:** `sudo journalctl CONTAINER_NAME=qod-manager -f`,
`CONTAINER_NAME=qod-worker`, `CONTAINER_NAME=qod-haproxy`; the units
themselves with `journalctl -u quack-on-demand` (preflight, database wait,
image pull), `-u qod-worker`, `-u qod-haproxy`.

**Teardown:** the managed PostgreSQL cluster has deletion protection on by
default (`db_deletion_protection = true`): set it to `false`, `terraform
apply`, then `terraform destroy`.

**State written before December 2026:** rewrite it once before the next plan,
as [Upgrading an existing state](../README.md#upgrading-an-existing-state)
describes (the OVH API changed the subnet and bucket identifiers).

## Status

`terraform validate` and `terraform test` (11 runs against mock providers:
fleet shape, listeners, private mode, size guards, input guards) pass, and
the cloud-init renders for a manager VM and a worker-only VM pass `bash -n`
and shellcheck. No real `terraform apply` has been run. Unverified until one:
Octavia `allowed_cidrs` on OVH, the floating IP on the load balancer VIP
through the Public Cloud Gateway's router, the `db1-15` flavor on the
`essential` plan, the HA failover of the managers in fleet mode, and the
`/health` path the health checks use.
