# QoD on OVHcloud Managed Kubernetes (MKS)

Creates an MKS cluster on a vRack private network, a private managed
PostgreSQL and an Object Storage bucket with its own S3 user, then installs
Quack on Demand with the shared module
[`terraform/modules/qod-kubernetes`](../../modules/qod-kubernetes/). Metrics go
to Prometheus and Grafana in the cluster. Logs go to Logs Data Platform when
you give it a stream, otherwise to Loki in the cluster.

## Architecture

Clients reach the managers through an Octavia load balancer on 31338 and
9494, from `flightsql_allowed_cidrs` only. The operator port-forwards 20900
and Grafana, unless `rest_ui_public` adds a second load balancer. Managers
and query pods use the private managed PostgreSQL and the bucket with static
S3 keys; `high_performance` switches to the `perf` endpoint. Metrics go to
Prometheus in the cluster, and logs to Logs Data Platform or Loki.

```mermaid
flowchart LR
  clients(["Clients<br/>flightsql_allowed_cidrs"])
  operator(["Operator<br/>kubectl"])
  subgraph ovh["OVHcloud Public Cloud project"]
    fip["Floating IP, Ext-Net"]
    subgraph vrack["vRack private network, VLAN 144, 192.168.144.0/24"]
      gw["Public Cloud Gateway, size S<br/>floating IP router, Standard plan egress"]
      lb["Octavia load balancer<br/>loadBalancerSourceRanges"]
      pg[("OVH managed PostgreSQL 16<br/>no public endpoint, ip_restrictions = subnet")]
      subgraph mks["MKS cluster, Free plan (or Standard)"]
        api["Kubernetes API"]
        otel["qod-otel collector<br/>DaemonSet, every node"]
        subgraph sys["System pool, 1 x c3-8"]
          mgr["QoD managers x2"]
          prom["Prometheus + Grafana"]
          loki["Loki<br/>(no telemetry_ldp)"]
        end
        subgraph qry["Query pool, 1 x c3-32, tainted"]
          qp["Query pods<br/>spill to 400 GB root disk"]
        end
      end
    end
    s3[("Object Storage bucket<br/>standard: s3.gra.io.cloud.ovh.net<br/>high_performance: s3.gra.perf.cloud.ovh.net")]
    s3user["S3 user + static keys<br/>policy: this bucket only<br/>Secret qod-s3"]
  end
  ldp["Logs Data Platform<br/>syslog TLS 6514 (telemetry_ldp)"]

  clients -->|"31338 Flight SQL<br/>9494 Quack TLS"| fip
  operator -->|"20900 if rest_ui_public<br/>(operator_cidr)"| fip
  fip --> gw
  gw --> lb
  lb -->|"Service qod-client"| mgr
  operator -->|"port-forward<br/>20900 REST/UI, 3000 Grafana"| api
  api --> mgr
  mgr -->|"schedules"| qp
  mgr -->|"catalog, TLS"| pg
  qp -->|"catalog, TLS"| pg
  qp -->|"S3 HTTPS, vhost"| s3
  s3user -.->|"static keys"| mgr
  s3user -.->|"static keys"| qp
  mgr -.->|"logs, metrics"| otel
  qp -.->|"logs, metrics"| otel
  otel -.->|"metrics"| prom
  otel -.->|"logs"| loki
  otel -.->|"logs"| ldp
```

```
 clients (flightsql_allowed_cidrs)                        you (kubectl)
     | 31338 Flight SQL, 9494 Quack                           | port-forward 20900, 3000
 +---v--------------------------------------------------------v------+
 | Octavia load balancer (floating IP, filters the client ranges)    |
 | vRack subnet 192.168.144.0/24 + Public Cloud Gateway              |
 |   system pool  c3-8   2 managers, Prometheus, Grafana,            |
 |                       Loki (without Logs Data Platform)           |
 |   query pool   c3-32  query pods (tainted), 400 GB root disk      |
 |   every node          collector (DaemonSet)                       |
 |   managed PostgreSQL  private endpoint, accepts the subnet only   |
 +-------------------------------------------------------------------+
     | S3 (vhost): s3.gra.io.cloud.ovh.net, or s3.gra.perf.cloud.ovh.net
     | logs: Logs Data Platform (syslog over TLS), or Loki in the cluster
```

## What it creates

| Resource | Default |
| --- | --- |
| vRack private network, subnet and Public Cloud Gateway ([`../modules/network`](../modules/network/)) | `192.168.144.0/24`, VLAN 144, gateway `s` |
| MKS cluster on that subnet | GRA9, Free plan, latest Kubernetes |
| System node pool | 1 x c3-8 (4 vCPU, 8 GB) |
| Query node pool: label `qod.starlake.ai/pool=query`, taint `qod.starlake.ai/query=true:NoSchedule` | 1 x c3-32 (16 vCPU, 32 GB, 400 GB root disk) |
| Managed PostgreSQL ([`../modules/postgres`](../modules/postgres/)), private only | essential, db1-15, PostgreSQL 16, databases `qod` and `postgres` |
| Bucket, S3 user and keys whose policy covers that bucket only ([`../modules/s3`](../modules/s3/)) | region `gra` |
| QoD, its NetworkPolicies, the client load balancer, telemetry | see the module README |

## Prerequisites

- An OVH Public Cloud project with a vRack (Control Panel, Public Cloud,
  Private Network; `GET /cloud/project/{serviceName}/vrack` answers).
- OVH API credentials with GET, POST, PUT and DELETE on
  `/cloud/project/<your project>/*`, in the environment: `OVH_ENDPOINT`,
  `OVH_APPLICATION_KEY`, `OVH_APPLICATION_SECRET`, `OVH_CONSUMER_KEY`.
- Room in the region's quotas (below).
- Terraform 1.12+, kubectl and jq.

## Quotas

A new project's GRA9 quota is 44 GB of RAM, 34 vCPU and 8 instances, and MKS
refuses a node pool that does not fit (`412 InsufficientRAMQuota`). The
defaults fit:

| Node pools | RAM | vCPU | Fits 44 GB |
| --- | --- | --- | --- |
| 1 x c3-8 + 1 x c3-32 (default) | 40 GB | 20 | yes |
| 1 x c3-8 + 1 x c3-16 (200 GB root disk) | 24 GB | 12 | yes |
| 2 x c3-8 + 1 x c3-32 (managers on two machines) | 48 GB | 24 | no: raise the quota |
| 1 x c3-8 + 1 x b3-64 (64 GB of RAM for query pods) | 72 GB | 20 | no: raise the quota |

With one system node both managers share it: QoD survives the loss of a
manager pod, not of that node. Raise the quota (Control Panel, Public Cloud,
Quota and Regions) and set `system_pool = { nodes = 2 }` for that. The stack
also takes 1 gateway (quota 4) and 1 load balancer and 1 floating IP per
exposed Service (quotas 10 and 15).

Query pods spill to their node's root disk, so the query pool refuses the
`-flex` and i1 flavors (50 GB root disk). Root disks of the others: b3-16
100 GB, b3-32 200 GB, b3-64 400 GB, c3-16 200 GB, c3-32 400 GB, r3-64 200 GB.

## Deploy

```bash
cd terraform/ovhcloud/kubernetes
cp terraform.tfvars.example terraform.tfvars    # set flightsql_allowed_cidrs
export TF_VAR_service_name=<project id>         # keep it out of committed files
terraform init
terraform apply                                  # about 30 minutes
eval "$(terraform output -raw kubeconfig_command)"   # writes ./kubeconfig (gitignored)
export KUBECONFIG=$PWD/kubeconfig
kubectl -n qod get pods
```

The kubeconfig holds the cluster's admin credentials: the command reads it
from the Terraform state, it is never an output.

| Variable | Default | Meaning |
| --- | --- | --- |
| `service_name` | (required) | Public Cloud project id |
| `region`, `plan` | `GRA9`, `free` | MKS region and plan (see Regions and plans) |
| `system_pool`, `query_pool` | c3-8 x 1, c3-32 x 1 | Node pools (see Quotas) |
| `s3_region` | `gra` | Object Storage region, lower case, same location as `region` |
| `object_storage_tier` | `standard` | `high_performance`: see Object storage tiers |
| `flightsql_allowed_cidrs` | `[]` | Who reaches Flight SQL and Quack; empty: nobody |
| `lb_snat_cidrs` | null (the subnet) | Address the load balancer delivers clients from (see Network) |
| `telemetry_ldp` | null | Logs Data Platform input; with `telemetry_ldp_token` |
| `db_deletion_protection` | `true` | Set false before `terraform destroy` |

`terraform.tfvars.example` lists the others.

## Regions and plans

MKS regions vary per project: `GET /cloud/project/{serviceName}/capabilities/kube/regions`.

- **Free plan** (validated in GRA9): GRA9, SBG5, DE1, UK1, WAW1, BHS5. Nodes
  have a public IP, which stays their default route: S3 traffic does not go
  through the gateway (Gateway S carries up to 200 Mbps).
- **Standard plan** (not yet validated by `tests/smoke.sh`): RBX-A,
  EU-WEST-PAR, EU-SOUTH-MIL, AP-SOUTH-MUM-1; `plan = "standard"` is required
  there and refused elsewhere.
  - Nodes have no public IP and egress through the gateway. The stack gives
    each query node a floating IP, so its S3 traffic uses the node's own
    bandwidth; size `gateway_model` for the rest.
  - EU-WEST-PAR and EU-SOUTH-MIL span 3 zones: set `availability_zone` (for
    example `eu-west-par-a`), and both pools go there. They offer no High
    Performance Object Storage.
  - The nodes reach the control plane through a private path, so the
    `kubernetes` endpoint may not be 10.3.0.1:6443. Check
    `kubectl get endpoints kubernetes` and add its address to `kube_api.cidrs`.
- Pair `region` and `s3_region`: GRA9 `gra`, SBG5 `sbg`, DE1 `de`, UK1 `uk`,
  WAW1 `waw`, BHS5 `bhs`, RBX-A `rbx`, EU-WEST-PAR `eu-west-par`,
  EU-SOUTH-MIL `eu-south-mil`.

## Network

- The stack owns the vRack network, the subnet and the gateway, so
  `terraform destroy` removes them. (Without a private network, MKS creates a
  `k8s-cluster-<id>` network and gateway that outlive the cluster.)
- Load balancers are Octavia: a floating IP on a VIP in the subnet. They do
  not keep the client IP; the pods see the load balancer's address in the
  subnet. `lb_snat_cidrs` therefore defaults to the subnet, so the client
  NetworkPolicy admits it, and `loadBalancerSourceRanges`
  (`flightsql_allowed_cidrs`) filters the clients at the load balancer. The
  trade-off: any machine in the subnet reaches 31338 and 9494 past that
  allow-list, so keep the subnet to this stack.
- Do not set `loadbalancer.openstack.org/proxy-protocol`: it carries the
  client IP, but QoD does not parse PROXY headers.

## Object storage tiers

| `object_storage_tier` | Endpoint | Class of the files QoD writes |
| --- | --- | --- |
| `standard` | `https://s3.<s3_region>.io.cloud.ovh.net` | Standard |
| `high_performance` | `https://s3.<s3_region>.perf.cloud.ovh.net` | High Performance |

High Performance is a class of each object, not a kind of bucket: the same
bucket, user and keys serve both endpoints. DuckDB sends no storage class, so
the endpoint decides it: an object written through `perf` lands in High
Performance, and reads back through `io` as `EXPRESS_ONEZONE`.

OVH keeps the `perf` endpoint "for backward compatibility purposes only" and
recommends `io`. If OVH retires it, `high_performance` will need a client
that asks for `EXPRESS_ONEZONE` through `io`, which DuckDB does not do today.
High Performance does not exist in eu-west-par and eu-south-mil: the plan
refuses it there.

## Logs Data Platform

1. Order a Logs Data Platform service in the OVHcloud Control Panel
   (Terraform cannot create the service itself).
2. Create a data stream for QoD (Control Panel, or the
   `ovh_dbaas_logs_output_graylog_stream` resource). Copy its write token
   (`X-OVH-TOKEN`) and the cluster host from its connection info, for example
   `gra1.logs.ovh.com`.
3. Set `telemetry_ldp = { host = "gra1.logs.ovh.com" }`, export
   `TF_VAR_telemetry_ldp_token=<write token>`, and apply.

The collector then ships the container logs as RFC 5424 syslog over TLS
(port 6514), with the token in the structured data, and Loki is not
installed. Search them in your LDP's Graylog or OpenSearch Dashboards. Metrics
stay in the cluster's Prometheus: OVH offers no metrics ingestion for
customer workloads yet.

## First use and query nodes

Once `KUBECONFIG` points at this cluster, the commands of the on-prem stack's
[First use](../../onprem/kubernetes/README.md#first-use),
[Query nodes](../../onprem/kubernetes/README.md#query-nodes) and
[Monitoring](../../onprem/kubernetes/README.md#monitoring) sections work as
they are. `terraform output -raw query_pool_placement` is the placement that
runs a pool's query pods on the query node pool.

## Security

- The database has no public endpoint. It accepts the subnet only
  (`ip_restrictions`), and the pods' PostgreSQL egress is narrowed to it.
  The OVH API keeps listing that restriction as `CREATING` on a private
  cluster, long after the cluster is `READY`; the nodes in the subnet connect
  all the same.
- The S3 keys belong to a user whose policy covers this bucket only; they
  live in a Kubernetes Secret.
- Terraform state holds secrets (database password, S3 keys, kubeconfig):
  keep it local and out of Git, or in an encrypted remote backend.

## Troubleshooting

- A state written before December 2026 fails to refresh the subnet or the
  bucket: see [Upgrading an existing state](../README.md#upgrading-an-existing-state).
- `412 InsufficientRAMQuota` on a node pool: see Quotas.
- The database creation refuses the region: the stack passes the datacenter
  of `region` (GRA for GRA9). Set `db_region` to one that
  `GET /cloud/project/{serviceName}/database/availability` lists for
  PostgreSQL.
- The OVH API refuses the `postgres` database (a reserved name): QoD can use
  the cluster's `defaultdb` as its maintenance database instead. In
  `postgres.tf`, delete the `ovh_cloud_project_database_database "postgres"`
  resource; in `qod.tf`, remove it from the module's `depends_on` and add
  `manager_env = { PG_ADMIN_DB = "defaultdb" }` to the module call. Then
  `terraform apply` again.
- The first apply fails in the Kubernetes or Helm resources (no host, or
  connection refused) because their providers read a cluster that does not
  exist yet: create the cluster and its node pools first, then the rest.

  ```bash
  terraform apply -target=ovh_cloud_project_kube_nodepool.system -target=ovh_cloud_project_kube_nodepool.query
  terraform apply
  ```
- A load balancer can get stuck in PROVISIONING or ERROR (an OVH-side
  conflict was seen during validation), and its Service then never goes: the
  cloud controller's finalizer cannot delete such a load balancer. Delete the
  load balancer and its floating IP through the OVH API or the Control Panel;
  the finalizer then clears by itself, and `terraform destroy` can finish. Do
  not remove the finalizer by hand.

## Teardown

```bash
terraform apply -var db_deletion_protection=false   # with the default true
terraform destroy
```

This deletes the catalog and every file in the bucket (the provider empties
it first). Destroy goes in this order: the QoD Services (with them the
Octavia load balancers and floating IPs) and namespaces; a 90-second wait so
the Cinder driver deletes the released volumes; the node pools and the
cluster; the database; the bucket and its user; then the gateway, the subnet
and the network.

## Tests

`terraform test` runs against mocked providers: no account, nothing created.

`tests/smoke.sh` creates the whole stack in a real project, runs the shared
cluster checks (TLS clients through the load balancer, telemetry, failover,
allow-list) and the OVH ones (the address pods see behind the load balancer,
the storage class of the files QoD writes, the private catalog and its
`ip_restrictions`, the query node's disk, the client NodePorts closed to the
internet, Logs Data Platform when configured), destroys everything and
proves through the OVH API that nothing is left. It is billed (about 1 hour);
its header lists the inputs.

`tests/smoke.sh` passed on 2026-12-02 in GRA9 (Free plan, Kubernetes
v1.36.6, 1 x c3-8 + 1 x c3-32), once per `object_storage_tier`, in about 30
minutes each:

- Pods saw the load balancer from the subnet.
- The database node took region GRA.
- Files written through `io` stayed in Standard, and files written through
  `perf` read back as `EXPRESS_ONEZONE`.
- The destroy left nothing in the project.
