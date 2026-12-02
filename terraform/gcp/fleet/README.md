# quack-on-demand on Google Cloud: fleet deployment

A Terraform stack that runs quack-on-demand (QoD) as a fleet on Google
Cloud: `worker_count` VMs, each running a QoD fleet worker, with QoD managers
(at least two, active-active) on the first `manager_count` of them. Everything
runs as Docker containers under systemd, on the host network, with the pinned
`starlakeai/quack-on-demand` image. The catalog lives in Cloud SQL for
PostgreSQL 16 and the DuckLake data in a GCS bucket; the VMs hold no durable
state. It is the multi-VM sibling of [`../single-node`](../single-node/).

## Architecture

Clients reach the managers through a passthrough load balancer on 31338 and
9494. The VM firewall admits `flightsql_allowed_cidrs`, and `operator_cidr`
on 20900 with `rest_ui_public`. Every VM runs a worker that heartbeats to a
live manager through its local HAProxy, and operators SSH in through IAP.
Managers and nodes use Cloud SQL through Private Service Access and the GCS
bucket with the HMAC key.

```mermaid
flowchart LR
  client(["Clients<br/>flightsql_allowed_cidrs"])
  operator(["Operator<br/>operator_cidr"])
  hub["Docker Hub<br/>QoD and HAProxy images"]
  subgraph proj["Google Cloud project"]
    lb["Passthrough NLB, managers only<br/>external IP, or internal host .5 (private)<br/>health check /health on 20900"]
    iap["IAP TCP forwarding<br/>the only SSH source"]
    subgraph vpc["VPC qod-vpc"]
      fw["VM firewall<br/>allow-lists, health checkers"]
      nat["Cloud NAT"]
      subgraph subnet["Subnet 10.42.0.0/24, no external IPs, Private Google Access"]
        subgraph mvm["Manager VMs w0 .. w(manager_count-1), 10.42.0.10+"]
          mgr["qod-manager, HA<br/>31338, 9494 TLS, 20900, 20901"]
          mwk["qod-worker<br/>quack node 21900"]
          mhap["qod-haproxy<br/>127.0.0.1:20990"]
        end
        subgraph wvm["Worker-only VMs, up to worker_count"]
          wk["qod-worker<br/>quack node 21900"]
          hap["qod-haproxy<br/>127.0.0.1:20990"]
        end
      end
    end
    psa["Private Service Access peering"]
    pg[("Cloud SQL PostgreSQL 16<br/>private IP, TLS required")]
    gcs[("GCS bucket<br/>DuckLake data, S3 XML API")]
    sa["Bucket service account<br/>roles/storage.objectAdmin"]
    hmac["HMAC key"]
    logs["journald on each VM"]
  end
  client -->|"31338 Flight SQL, 9494 Quack"| lb
  operator -->|"20900 only if rest_ui_public"| lb
  lb --> fw
  fw --> mgr
  operator -->|"22 SSH, tunnel to 20900"| iap
  iap -->|"22"| fw
  mwk -->|"heartbeats"| mhap
  wk -->|"heartbeats"| hap
  mhap -->|"20900"| mgr
  hap -->|"20900"| mgr
  mgr -->|"assignments, queries 21900"| wk
  mgr -->|"21900"| mwk
  mgr -->|"5432 TLS"| psa
  wk -->|"5432 TLS"| psa
  psa --> pg
  mgr -->|"S3 XML API"| gcs
  wk -->|"S3 XML API"| gcs
  subnet -->|"image pulls"| nat
  nat --> hub
  sa -.->|"objectAdmin"| gcs
  sa -.-> hmac
  hmac -.->|"manager env file, then node assignments"| mgr
  mgr -.->|"logs"| logs
```

## Topology

```
          clients (flightsql_allowed_cidrs)          operator
                       |                                 |
                       v                                 v (IAP, 35.235.240.0/20)
         +-----------------------------+                 |
         | passthrough NLB             |                 |
         | 31338 FlightSQL, 9494 DuckDB|                 |
         | (+ 20900 if rest_ui_public) |                 |
         +-----------------------------+                 |
             |  managers only, /health on 20900         |
   +---------+-----------+-----------------+            |
   v                     v                 |            |
+------------------+  +------------------+ +------------------+
| VM 0 (10.42.0.10)|  | VM 1 (10.42.0.11)| | VM 2 (10.42.0.12)|  ... worker_count VMs
| qod-manager      |  | qod-manager      | |                  |
| qod-worker :21900|  | qod-worker :21900| | qod-worker :21900|
| qod-haproxy      |  | qod-haproxy      | | qod-haproxy      |
+------------------+  +------------------+ +------------------+
   |   no external IPs; egress through Cloud NAT; Private Google Access
   v
 Cloud SQL (private IP, TLS required)      GCS bucket (HMAC key, bucket-scoped)
```

- **qod-manager** (VMs `0 .. manager_count-1`): a manager replica in the
  fleet runtime with HA on (`QOD_RUNTIME_TYPE=fleet`, `QOD_HA_ENABLED=true`).
  Every replica serves clients; the leader, elected through PostgreSQL, runs
  reconciliation and maintenance. Each replica advertises its own
  `QOD_INTERNAL_URL` (`http://<its IP>:20901`) for node verdict calls.
- **qod-worker** (every VM): `qod fleet join`, one fleet server and one quack
  node on `<VM IP>:21900`. It holds only the join token: the manager sends
  the PostgreSQL and storage settings and keys in each assignment. Joins are
  auto-approved from the fleet subnet only.
- **qod-haproxy** (every VM): a local TCP proxy on `127.0.0.1:20990` over
  every manager's REST port, health-checked on `/health`. The worker
  heartbeats to it, so it keeps reaching a live manager when one is down.
- VM `i` gets the fixed internal IP `10.42.0.<10+i>` (host `10+i` of
  `subnet_cidr`); the internal load balancer in private mode gets host 5.

## Variables

| Variable | Default | Meaning |
| --- | --- | --- |
| `worker_count` | `3` | Fleet VMs; every VM runs a worker (2 to 200) |
| `manager_count` | `2` | Managers, at least 2, at most `worker_count`; they run on the first VMs |
| `network_mode` | `public` | `public`: the load balancer has an external IP. `private`: internal load balancer. VMs never have external IPs |
| `machine_type` | `e2-standard-4` | Every VM (4 vCPU / 16 GB). Pick an n2/n2d/c3 type for `local_ssd_count > 0` |
| `local_ssd_count` | `0` | Local NVMe SSDs per VM for DuckDB spill |
| `flightsql_allowed_cidrs` | `[]` | Who reaches 31338 and 9494 through the load balancer (empty = nobody) |
| `operator_cidr` | required | Who reaches REST/UI (20900) through the load balancer when `rest_ui_public` |
| `rest_ui_public` | `false` | Forward 20900 on the load balancer |
| `db_tier`, `db_max_connections` | `db-custom-2-7680`, `400` | Cloud SQL size; every node holds its own catalog connections (at least 200) |
| `db_deletion_protection` | `true` | Cloud SQL deletion protection |
| `qod_version`, `haproxy_image` | `0.14.2`, `haproxy:3.0.31` | Exact pins only |
| `duckdb_memory_fraction` | `0.5` | Node `memory_limit` as a share of VM RAM (manager VMs share RAM with the JVM) |
| `tls_mode` | `self-signed` | One Terraform-generated certificate on every manager; `provided` installs `tls_cert_pem`/`tls_key_pem` instead |

## Usage

Credentials come from the environment, never from tfvars: Application
Default Credentials (`gcloud auth application-default login`) or a key file
named by `GOOGLE_APPLICATION_CREDENTIALS`. The stack enables Compute, Cloud
SQL Admin, Service Networking, Storage and IAM, and leaves them enabled on
destroy.

```bash
cd fleet
cp terraform.tfvars.example terraform.tfvars   # project, operator_cidr, flightsql_allowed_cidrs, ssh_public_key, admin_password
terraform init
terraform apply
```

Cloud SQL is the long pole of the apply. Then wait for cloud-init on every
VM (names in `terraform output vm_names`), through IAP:

```bash
for vm in $(terraform output -json vm_names | jq -r '.[]'); do
  gcloud compute ssh "ubuntu@$vm" --zone <zone> --tunnel-through-iap -- 'sudo cloud-init status --wait'
done
terraform output -raw flightsql_endpoint   # <lb>:31338, TLS (self-signed unless tls_mode = "provided")
terraform output -raw duckdb_endpoint      # ATTACH 'quack:<lb>:9494'
```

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

On manager 0 (`$(terraform output -raw ssh_manager0)` opens a shell there),
sign in once inside the manager container, then list the fleet servers:

```bash
sudo docker exec -it qod-manager qod login --url http://127.0.0.1:20900   # user admin, password = admin_password
sudo docker exec qod-manager qod fleet servers
```

Every VM should be listed and reachable. In `network_mode = "private"` the
load balancer address is internal: reach it from the VPC, a VPN or peering.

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
`sudo cat /etc/quack-on-demand.env` (`QOD_ADMIN_PASSWORD`, `QOD_S3_*` for
the HMAC key, `QOD_PG_PASSWORD`; the
join token is in `/etc/qod/worker.env` on every VM). The same secrets travel
in each manager VM's `user-data` metadata, which anyone who can read the
instance in this project (for example `roles/viewer`) can see; on the VM
only root can read it. Worker-only VMs carry the join token only.

**Inside the fleet** traffic is plain HTTP: heartbeats (which carry the join
token), node assignments (which carry the PostgreSQL and storage credentials)
and the managers' calls to the nodes. QoD's fleet mode works that way and
needs a private network between managers and servers. Here the fleet ports
are open only to the fleet subnet: keep other machines off it.

**Scaling.** Raise `worker_count` and apply: the new VMs boot and join.
Lowering it destroys the highest-numbered VMs: their nodes go away with them,
and QoD reassigns their slots after `reassignAfterSec` (600 s by default).
`manager_count`, like everything else rendered into the VMs' scripts, reaches a
VM only when that VM is replaced (see Upgrade): after changing it, rebuild the
VMs whose role changed, then the others one at a time so their heartbeat
proxies list the new managers. Until it is rebuilt, a VM that stopped being a
manager still runs one and holds its secrets.

**Upgrade (rolling).** Set the new `qod_version` in `terraform.tfvars` and
apply: nothing restarts, because an apply never replaces a fleet VM for a
changed script (the VMs ignore it). Then roll the VMs one at a time, managers
first, so at least one manager stays up. Drain each VM's server first
(`qod fleet drain <name>`) so its node moves before the VM goes, and undrain it
(`qod fleet undrain <name>`) once `qod fleet servers` shows it back. Per VM,
either:

- rebuild it: `terraform apply
  -replace='module.fleet_vm.google_compute_instance.vm[<i>]'`, a fresh VM with
  the new script and the newest Ubuntu image; or
- upgrade in place: set `QOD_VERSION=<new>` in `/etc/qod/worker.env` (every VM)
  and `/etc/quack-on-demand.env` (managers), then `sudo systemctl restart
  qod-worker` (and `quack-on-demand` on managers; worker-only VMs have no
  manager unit). Each unit pulls the new tag once.

Either way `terraform.tfvars` and the VMs agree, so a later rebuild keeps the
version.

**Logs:** `sudo journalctl CONTAINER_NAME=qod-manager -f`, `CONTAINER_NAME=qod-worker`,
`CONTAINER_NAME=qod-haproxy`; `sudo journalctl -u quack-on-demand` (or
`-u qod-worker`) for the units themselves (preflight, database wait, image
pull).

**Rebuild one VM:** `terraform apply -replace='module.fleet_vm.google_compute_instance.vm[<i>]'`.

**Teardown:** the Cloud SQL instance has deletion protection on by default
(`db_deletion_protection = true`), so `terraform destroy` refuses it. Set it
to `false`, `terraform apply`, then `terraform destroy`. The bucket is not
`force_destroy`: empty it first (`gcloud storage rm -r gs://$(terraform output -raw ducklake_bucket)/**`)
or the destroy stops on it.

## Status

`terraform validate` and `terraform test` (11 runs against mock providers,
covering the topology rules, both network modes, the REST listener and the
input guards) pass. A real-project `terraform apply` has not been run yet.
Unverified until one: QoD fleet HA end to end on GCP (heartbeats through the
local proxy, node verdict calls between VMs, leader failover behind the
passthrough load balancer), the load balancer health check against
`/health` on every replica, DuckDB's object deletes against GCS's
S3-compatible XML API (maintenance cleanup), and local SSD discovery. Treat
this stack as ready for a first real apply, not as a validated production
deployment.
