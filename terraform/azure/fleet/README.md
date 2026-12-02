# quack-on-demand fleet on Microsoft Azure

A Terraform stack that runs QoD as a fleet: `worker_count` VMs that each run a
QoD fleet worker (one quack node), with `manager_count` (at least 2) of them
also running a QoD manager. The managers are active-active, with a leader
elected through PostgreSQL, behind one Azure Standard load balancer. Every
QoD process is the pinned `starlakeai/quack-on-demand` Docker image under
systemd, on the host network. The catalog is Azure Database for PostgreSQL
Flexible Server (private access), the DuckLake data is Azure Blob Storage.

It is the fleet sibling of [`../single-node`](../single-node/) and reuses its
modules (network, postgres, storage) plus two of its own:
[`../modules/fleet-vm`](../modules/fleet-vm/) and
[`../modules/fleet-lb`](../modules/fleet-lb/).

## Architecture

Clients reach the Standard load balancer on 31338 and 9494, and the NSG
filters them with `flightsql_allowed_cidrs`. The operator gets SSH to
manager 0 through a NAT rule from `operator_cidr`, and tunnels 20900 unless
`rest_ui_public` is set. Every VM runs a worker that heartbeats to a manager
through its local HAProxy and gets its assignments on 21900. The VMs have no
public IP and reach Blob Storage through the NAT gateway.

```mermaid
flowchart LR
  client(["Clients"])
  op(["Operator"])
  subgraph rg["Resource group prefix-rg"]
    lb["Azure Standard LB<br/>public IP, or private .6"]
    subgraph vnet["VNet 10.42.0.0/16"]
      subgraph vmsub["VM subnet 10.42.1.0/24, NSG, no public IPs"]
        subgraph mvm["Manager VMs .10, .11 (manager_count)"]
          mgr["qod-manager<br/>active-active"]
          hpm["qod-haproxy<br/>127.0.0.1:20990"]
          wm["qod-worker, quack node<br/>scratch: NVMe, temp or OS disk"]
        end
        subgraph wvm["Worker-only VMs .12 and up (worker_count)"]
          hpw["qod-haproxy<br/>127.0.0.1:20990"]
          ww["qod-worker, quack node<br/>scratch: NVMe, temp or OS disk"]
        end
      end
      subgraph pgsub["PostgreSQL subnet 10.42.2.0/24, delegated"]
        pg[("Flexible Server PostgreSQL 16<br/>private access, leader election")]
      end
    end
    nat["NAT gateway<br/>only egress"]
    blob[("Storage account<br/>container ducklake")]
  end
  journal["journald, local to each VM<br/>logs"]

  client -->|"31338 Flight SQL, 9494 Quack TLS<br/>flightsql_allowed_cidrs"| lb
  op -->|"22 SSH NAT rule, 20900 if rest_ui_public<br/>operator_cidr"| lb
  lb -->|"31338, 9494<br/>probe /health 20900"| mgr
  lb -->|"22 to manager 0"| mvm
  wm -->|"heartbeat"| hpm
  ww -->|"heartbeat"| hpw
  hpm -->|"20900"| mgr
  hpw -->|"20900"| mgr
  mgr -->|"assignments, 21900"| wm
  mgr -->|"assignments, 21900"| ww
  mgr -->|"5432"| pg
  wm -->|"5432 catalog"| pg
  ww -->|"5432 catalog"| pg
  vmsub -->|"egress"| nat
  nat -->|"az://ducklake/qod"| blob
  mgr -.->|"connection string, sent to nodes"| blob
  vmsub -.->|"logs"| journal
```

## Topology

```
              clients (flightsql_allowed_cidrs)   operator_cidr
                        |                               |
                        v                               v
       +--------------------------------------------------------------+
       | Azure Standard load balancer (public IP, or private .6)      |
       |  31338 FlightSQL, 9494 DuckDB quack:  -> every manager       |
       |  20900 REST/UI (only when rest_ui_public) -> every manager   |
       |  22 SSH (NAT rule)                    -> manager 0 only      |
       |  health probe: HTTP GET /health on 20900                     |
       +--------------------------------------------------------------+
                        |
   VM subnet 10.42.1.0/24 (NSG; no public IPs; egress via NAT gateway)
   +------------------+  +------------------+  +------------------+
   | vm0 .10          |  | vm1 .11          |  | vm2 .12          |
   |  qod-manager     |  |  qod-manager     |  |                  |
   |  qod-worker      |  |  qod-worker      |  |  qod-worker      |
   |  qod-haproxy     |  |  qod-haproxy     |  |  qod-haproxy     |
   +------------------+  +------------------+  +------------------+
        |   every worker heartbeats to 127.0.0.1:20990 (HAProxy),
        |   which forwards to a healthy manager's :20900
        v
   Flexible Server (delegated subnet, private DNS)   Blob Storage (az://ducklake/qod)
```

- **Workers** hold only the join token. The managers send the catalog and
  Blob Storage settings in each node assignment.
- **Managers** each carry their own `QOD_INTERNAL_URL` (`http://<vm ip>:20901`).
  The fleet's nodes call that address back for their statements' verdicts.
- **Heartbeats:** `qod fleet join` talks to exactly one manager URL. The local
  HAProxy gives it one that survives a manager loss.
- **Addresses:** VM `i` gets the static address `.(10 + i)` of the VM subnet.
  VMs `0 .. manager_count-1` are the managers.

| Variable | Default | Meaning |
| --- | --- | --- |
| `worker_count` | `3` | VMs, each with a worker (2 to 200) |
| `manager_count` | `2` | Managers on VMs `0 .. manager_count-1` (at least 2, at most `worker_count`) |
| `network_mode` | `public` | `public`: the load balancer has a static public IP. `private`: private frontend `.6` in the VM subnet. VMs never have public IPs. |
| `vm_size` | `Standard_D4s_v5` | Size of every VM |
| `flightsql_allowed_cidrs` | `[]` | Who reaches 31338 and 9494 (empty = closed) |
| `operator_cidr` | required | Who reaches SSH (and REST/UI when `rest_ui_public`) |
| `rest_ui_public` | `false` | Balance 20900 on the load balancer |
| `db_sku` | `B_Standard_B2s` | Flexible Server SKU (429 connections, 414 of them for users) |
| `qod_version` | `0.14.2` | QoD image tag, exact versions only |
| `haproxy_image` | `haproxy:3.0.31` | Heartbeat proxy image, exact versions only |
| `duckdb_memory_fraction` | `0.5` | Share of each VM's RAM for its quack node |
| `admin_password` | required | Same on every manager, 12+ characters |
| `tls_mode` | `self-signed` | `self-signed`: one Terraform-generated certificate on every manager (FlightSQL clients skip verification, DuckDB pins it). `provided`: `tls_cert_pem` / `tls_key_pem` on every manager. |

## Usage

Credentials come from the environment, never from tfvars: `az login` (or a
service principal through `ARM_CLIENT_ID`, `ARM_CLIENT_SECRET`,
`ARM_TENANT_ID`) and the target subscription in `ARM_SUBSCRIPTION_ID`, which
azurerm 4.x requires.

```bash
cd fleet
cp terraform.tfvars.example terraform.tfvars   # operator_cidr, flightsql_allowed_cidrs, ssh_public_key, admin_password
terraform init
terraform apply
```

Flexible Server is the long pole of the apply. Then wait for cloud-init on
each VM. Manager 0 is reached through the load balancer's SSH NAT rule, the
other VMs through it as a jump host:

```bash
LB=$(terraform output -raw lb_address)            # network_mode = "private": run from a host that reaches the VNet
ssh ubuntu@"$LB" 'sudo cloud-init status --wait && systemctl is-active quack-on-demand qod-worker qod-haproxy'
for ip in $(terraform output -json worker_ips | jq -r '.[1:][]'); do
  ssh -J ubuntu@"$LB" ubuntu@"$ip" 'sudo cloud-init status --wait && systemctl is-active qod-worker qod-haproxy'
done
```

On manager 0, sign in once inside the manager container, then list the fleet
servers:

```bash
ssh -t ubuntu@"$LB"      # manager 0
sudo docker exec -it qod-manager qod login --url http://127.0.0.1:20900   # user admin, password = admin_password
sudo docker exec qod-manager qod fleet servers
```

Clients use `terraform output -raw flightsql_endpoint` (FlightSQL, TLS) or
`ATTACH '$(terraform output -raw duckdb_endpoint)'` in DuckDB. FlightSQL and
9494 stay closed until `flightsql_allowed_cidrs` lists your ranges.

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

**Secrets** are never Terraform outputs. Read them on a manager:
`ssh ubuntu@"$LB" sudo cat /etc/quack-on-demand.env`
(`QOD_ADMIN_PASSWORD`, `QOD_AZURE_CONNECTION_STRING`, `QOD_PG_PASSWORD`,
`QOD_FLEET_JOIN_TOKEN`).

**Inside the fleet** traffic is plain HTTP: heartbeats (which carry the join
token), node assignments (which carry the PostgreSQL and storage credentials)
and the managers' calls to the nodes. QoD's fleet mode works that way and
needs a private network between managers and servers. Here the fleet ports
are open only to the fleet subnet: keep other machines off it.

**Scaling.** Raise `worker_count` and apply: the new VMs boot and join. New VMs
continue the `.(10 + i)` address sequence. Lowering it destroys the
highest-numbered VMs without draining them: the nodes they host are lost until
the managers reassign their slots. `manager_count`, like everything else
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
  -replace='module.vms.azurerm_linux_virtual_machine.vm[<i>]'`, a fresh VM with
  the new script and the newest Ubuntu image; or
- upgrade in place: set `QOD_VERSION=<new>` in `/etc/qod/worker.env` (every VM)
  and `/etc/quack-on-demand.env` (managers), then `sudo systemctl restart
  qod-worker` (and `quack-on-demand` on managers; worker-only VMs have no
  manager unit). Each unit pulls the new tag once.

Either way `terraform.tfvars` and the VMs agree, so a later rebuild keeps the
version.

**Logs:** `sudo journalctl CONTAINER_NAME=qod-manager -f` (managers),
`CONTAINER_NAME=qod-worker`, `CONTAINER_NAME=qod-haproxy`; the units themselves
with `sudo journalctl -u quack-on-demand -u qod-worker -u qod-haproxy`
(preflight, database wait, image pulls).

**Rebuild one VM:** `terraform apply -replace='module.vms.azurerm_linux_virtual_machine.vm[2]'`.

**Teardown:** `terraform destroy` removes the resource group content,
Flexible Server included, with no final backup: export what you need first.
The storage account and its container go too, data included.

## Network filtering

The VM subnet's NSG opens, from outside the VNet, only:
- 31338 and 9494 from `flightsql_allowed_cidrs`;
- 22 from `operator_cidr`;
- 20900 from `operator_cidr` when `rest_ui_public` is set.

The load balancer passes the client's source IP through, so these rules filter
clients directly. Between the VMs, the subnet itself may reach 22, 9494,
20900, 20901, 21900 and 31338. A `deny-vnet-inbound` rule then overrides
Azure's default `AllowVnetInBound`, which would admit every address tagged
`VirtualNetwork`: peered VNets and VPN or ExpressRoute ranges as well as this
VNet. The load balancer's health probes still pass
(`AllowAzureLoadBalancerInBound`). The load balancer rules disable outbound
SNAT: egress is the NAT gateway only.

## Status

`terraform validate` and `terraform test` (10 runs against mock providers:
topology, both network modes, REST/UI rule, and the input guards) pass, and
the cloud-init renders for a manager VM and a worker-only VM, in both TLS
modes, pass `bash -n` and shellcheck. A real-subscription `terraform apply`
has not been run yet. Unverified until one:
- the fleet join and HA handover on Azure;
- HAProxy's `/health` checks against the managers;
- the load balancer probe and NAT rule;
- scratch disk detection.

Treat this stack as ready for a first real apply, not as a validated
production deployment.
