# QoD on Amazon EKS

Creates an EKS cluster and everything QoD needs around it, then installs
Quack on Demand with the shared `qod-kubernetes` module: a VPC, EKS 1.35 with
a system node group and a query node group on instance-store NVMe, RDS
PostgreSQL for the catalogs, an S3 bucket (or an S3 Express One Zone directory
bucket) for the DuckLake files, and CloudWatch for metrics and logs. QoD and
the collector reach S3 and CloudWatch through EKS Pod Identity: no access key
exists anywhere.

## Architecture

Clients reach the managers through the `qod-client` NLB on 31338 and 9494,
from `flightsql_allowed_cidrs` only. The operator uses the EKS API from
`operator_cidr` and port-forwards 20900, unless `rest_ui_public` adds a
second NLB. Query pods run on the tainted NVMe nodes and read S3, or S3
Express One Zone with `high_performance`, through Pod Identity. The
collector ships metrics and logs to CloudWatch with its own Pod Identity
role.

```mermaid
flowchart LR
  client(["Clients"])
  operator(["Operator"])
  subgraph vpc["VPC 10.42.0.0/16"]
    subgraph pub["Public subnets, 2 AZs"]
      nlb["NLB qod-client<br/>when flightsql_allowed_cidrs is set"]
      nlbadmin["NLB qod-admin-ui<br/>rest_ui_public only"]
      nat["NAT gateway"]
    end
    s3ep["S3 gateway endpoint"]
    s3xep["S3 Express gateway endpoint<br/>high_performance only"]
    subgraph priv["Private subnets, 2 AZs"]
      subgraph eks["EKS 1.35"]
        api["EKS API endpoint<br/>public for operator_cidr only"]
        subgraph sys["System node group, 2 x m6i.xlarge"]
          mgr["QoD managers x2, HA"]
        end
        subgraph qng["Query node group, 2 x r5d.2xlarge<br/>tainted, instance-store NVMe RAID0"]
          qp["Query pods<br/>spill on NVMe"]
        end
        col["OTel Collector<br/>DaemonSet, every node"]
        pia["Pod Identity agent<br/>every node"]
      end
      rds[("RDS PostgreSQL 16")]
    end
  end
  s3[("S3 bucket<br/>object_storage_tier = standard")]
  s3x[("S3 Express One Zone<br/>directory bucket, one AZ")]
  iamqod["IAM role qod-s3"]
  iamcol["IAM role qod-collector"]
  cw["CloudWatch Logs + EMF metrics<br/>/qod/name_prefix"]

  client -->|"31338 Flight SQL, 9494 Quack TLS<br/>flightsql_allowed_cidrs"| nlb
  nlb --> mgr
  operator -->|"443 kubectl, port-forward 20900<br/>operator_cidr"| api
  operator -->|"20900<br/>operator_cidr"| nlbadmin
  nlbadmin --> mgr
  api --> mgr
  mgr -->|"8080"| qp
  mgr -->|"5432"| rds
  qp -->|"5432"| rds
  qp -->|"S3 API"| s3ep
  s3ep --> s3
  qp -->|"zonal endpoint"| s3xep
  s3xep --> s3x
  iamqod -.->|"Pod Identity"| pia
  iamcol -.->|"Pod Identity"| pia
  pia -.->|"credentials"| qp
  pia -.->|"credentials"| col
  mgr -.->|"metrics, logs"| col
  qp -.->|"logs"| col
  col -.->|"telemetry_destination = cloudwatch"| cw
  eks -->|"egress"| nat
```

```
   clients (flightsql_allowed_cidrs)                 you (operator_cidr)
          | 31338 Flight SQL, 9494 quack:  (NLB)       | EKS API, kubectl
   +------v--------------------------------------------v---------------+
   | VPC  public subnets: NLB, NAT        private subnets: nodes, RDS  |
   |  EKS  system nodes: 2 managers (HA), CoreDNS, EBS CSI controller  |
   |       query nodes (tainted, NVMe RAID0): query pods               |
   |       every node: OTel Collector, Pod Identity agent, VPC CNI     |
   |  RDS PostgreSQL 16 <- managers, query pods (5432, cluster SG)     |
   +--------------------------------------------------------------------+
        | Pod Identity                         | Pod Identity
   S3 bucket (or S3 Express One Zone)     CloudWatch Logs + metrics (EMF)
```

## Prerequisites

- An AWS account and credentials that can create VPC, EKS, EC2, RDS, S3,
  IAM and CloudWatch Logs resources.
- The AWS CLI v2 on PATH: the kubernetes and helm providers authenticate with
  `aws eks get-token`, and so does kubectl.
- Terraform 1.12+, kubectl.
- Quotas in the region: "Running On-Demand Standard instances" of at least
  24 vCPU with the defaults (2 x m6i.xlarge, 2 x r5d.2xlarge); one Elastic IP
  (NAT gateway).
- One stack per `name_prefix` in an account: the IAM role names derive from
  it and IAM is global to the account, so two stacks with the same
  `name_prefix` collide even in different regions; the RDS instance, the log
  groups and the cluster collide within a region. The fleet and single-node
  stacks use the same default, `qod`: give each stack its own prefix.

## Deploy

```bash
cd terraform/aws/kubernetes
cp terraform.tfvars.example terraform.tfvars   # operator_cidr, flightsql_allowed_cidrs
terraform init
terraform apply                                # about 20 minutes
eval "$(terraform output -raw kubeconfig_command)"
export KUBECONFIG=$PWD/$(terraform output -raw cluster_name).kubeconfig
kubectl -n qod get pods
```

The kubeconfig goes to its own file in this directory (gitignored), never to
`~/.kube/config`.

If the first apply fails in the kubernetes or helm resources (the cluster's
endpoint does not exist yet when Terraform plans them), create the cluster
and what QoD needs on it first, then apply everything:

```bash
terraform apply \
  -target=aws_eks_node_group.system -target=aws_eks_node_group.query \
  -target=aws_eks_addon.coredns -target=aws_eks_addon.ebs_csi \
  -target=aws_eks_access_policy_association.admin
terraform apply
```

Changing `service_cidr` or `name_prefix` later replaces the cluster, and with
it everything the kubernetes and helm providers manage, while those providers
still point at the old cluster: `terraform destroy` first, then apply with the
new values.

| Variable | Default | What it does |
| --- | --- | --- |
| `operator_cidr` | required | The only public range that reaches the EKS API endpoint (and 20900 with `rest_ui_public`) |
| `flightsql_allowed_cidrs` | `[]` | Who reaches 31338 and 9494 through the NLB. Empty: no load balancer, nobody |
| `region` | `eu-west-3` | AWS region |
| `name_prefix` | `qod` | Prefix of every name; the cluster name |
| `kubernetes_version` | `1.35` | EKS version |
| `vpc_cidr` / `service_cidr` | `10.42.0.0/16` / `172.20.0.0/16` | Must not overlap. The `kubernetes` Service ClusterIP is the first host of `service_cidr` |
| `system_instance_type` / `system_node_count` | `m6i.xlarge` / `2` | Managers, CoreDNS, the EBS CSI controller |
| `query_instance_type` / `query_node_count` | `r5d.2xlarge` / `2` | Query nodes; an instance-store type |
| `object_storage_tier` | `standard` | `high_performance`: S3 Express One Zone (see below) |
| `express_subnet_index` | `0` | Which private subnet's AZ holds the directory bucket and the query nodes |
| `bucket_force_destroy` | `false` | Let destroy delete a bucket that still holds DuckLake files |
| `db_instance_class` | `db.t3.medium` | RDS class (about 400 connections) |
| `telemetry_destination` | `cloudwatch` | `in_cluster`, `otlp`, `remote_write` or `none` |
| `cloudwatch_retention_days` | `30` | Retention of the QoD log groups |
| `manager_replicas` | `2` | Managers in HA mode |
| `rest_ui_public` | `false` | Opens 20900 to `operator_cidr` through a second NLB |
| `lb_annotations` | NLB | Annotations of the client and admin Services |
| `cluster_admin_arns` | `[]` | More cluster admins, besides the identity running Terraform |
| `tls_mode` | `self-signed` | `provided` with `tls_cert_pem` / `tls_key_pem` |

Outputs: `cluster_name`, `kubeconfig_command`, `namespace`, `lb_address` (an
NLB hostname, null until `flightsql_allowed_cidrs` is set), `admin_ui_command`,
`admin_password_command`, `tls_cert_pem`, `telemetry_console_url` (CloudWatch
console), `grafana_command` and `grafana_password_command` (with
`in_cluster`), `query_pool_placement`, `postgres_host`,
`postgres_password_command`, `bucket`, `s3_endpoint`, `data_path`, `vpc_id`. Secrets are never outputs: the commands read them from the
cluster.

## Costs

On-demand prices in eu-west-3, December 2026, defaults, before data transfer,
S3 and CloudWatch usage:

| Item | Per hour (USD) |
| --- | --- |
| EKS control plane | 0.10 |
| 2 x m6i.xlarge (system) | 0.45 |
| 2 x r5d.2xlarge (query) | 1.35 |
| RDS db.t3.medium, 20 GiB gp3 | 0.09 |
| NAT gateway, NLB, EBS root volumes | about 0.10 |
| **Total** | **about 2.10 (about 1,500 per month)** |

An empty `flightsql_allowed_cidrs` means no NLB. CloudWatch bills log
ingestion per GB and every metric and dimension set as a custom metric. The
module bounds them with `metric_declarations` on its two EMF exporters
(QoD's series per manager, tenant and pool; the QoD pods' CPU and memory) and
drops unselected series in the collector, so they are not ingested as log
events either: see the
[module README, "Telemetry"](../../modules/qod-kubernetes/README.md#telemetry).
Widening the bound is a change to the module. Query nodes are the bulk of the
bill: size `query_node_count` to your pools.

## First use

Same as the on-prem stack (`terraform/onprem/kubernetes/README.md`, "First
use"): create a tenant, a database and a pool from a manager pod, then query
through `lb_address` with `qod sql` or DuckDB. The NLB takes 1 to 2 minutes to
resolve and pass its health checks after the first apply.

## Query nodes

The query node group is tainted `qod.starlake.ai/query=true:NoSchedule` and
labelled `qod.starlake.ai/pool=query`. Its launch template carries a nodeadm
`NodeConfig` with `localStorage.strategy: RAID0`: at boot, nodeadm builds a
RAID0 from every instance-store NVMe disk and puts `/var/lib/kubelet`,
`/var/lib/containerd` and `/var/log/pods` on it, so a query pod's spill
(an emptyDir on `/duckdb-tmp`) lands on NVMe. The instance type must have
instance store: `r5d`, `m5d`, `c5d`, `i4i`... (`m6id` and `r6id` are not
offered in eu-west-3).

QoD pools run their query pods anywhere unless their cohorts carry a
placement. Pin each pool to the query nodes:

```bash
terraform output -raw query_pool_placement      # the placement block
kubectl -n qod exec "$POD" -- qod manifest export > manifest.yaml
# under the pool, add:
#   cohorts:
#     - placement: <the block above>
#       distribution: { writeonly: 0, readonly: 0, dual: 1 }
kubectl -n qod exec -i "$POD" -- qod manifest import - < manifest.yaml
```

## high_performance: S3 Express One Zone

`object_storage_tier = "high_performance"` replaces the bucket with an S3
Express One Zone directory bucket, `<name>-ducklake-<suffix>--<az-id>--x-s3`,
in the AZ of the private subnet `express_subnet_index`, and pins the query
node group to that subnet. QoD reaches it through its zonal endpoint,
`s3express-<az-id>.<region>.amazonaws.com`, virtual-host style, with a
DuckLake data path ending in `/`; a gateway VPC endpoint keeps that traffic
off the NAT gateway. The QoD role may only call `s3express:CreateSession` on
that bucket, which authorizes every zonal operation.

Validated with DuckDB 2.0.1 (QoD 0.16.1's) in eu-west-3: reads, writes,
multipart uploads, deletes, time travel and every DuckLake maintenance call.
Caveats:

- **Globs:** a directory bucket only lists prefixes that end in `/`. In a
  glob, the text before the first wildcard must end in `/`:
  `s3://b/dir/*.parquet` and `s3://b/dir/**/*.parquet` work,
  `s3://b/dir/part_*.parquet` and `s3://b/t*/x.parquet` fail with
  `400 InvalidRequest`. DuckLake itself never sends such a prefix.
- **One AZ:** the data lives in one AZ. Losing the AZ loses access (and the
  bucket is not replicated); pods outside the AZ work but pay cross-AZ
  latency and transfer, hence the pinned query nodes. Managers stay in both
  AZs.
- **AZ support:** S3 Express One Zone is offered in some AZs only. If the
  bucket fails to create, try `express_subnet_index = 1`.
- **Price:** storage costs several times S3 Standard per GB; requests cost
  less. Size the tier to the hot working set.

## Monitoring

With `cloudwatch` (default), an OpenTelemetry Collector DaemonSet ships QoD's
metrics as CloudWatch embedded metric format (namespace
`cloudwatch_metrics_namespace`, default `QoD`) and the QoD pods' logs to
CloudWatch Logs, under `/qod/<name_prefix>`. The stack creates the log groups
with `cloudwatch_retention_days`, so destroy removes them. `telemetry_console_url`
opens both in the console. Metrics already sent stay in CloudWatch after
destroy (AWS keeps them up to 15 months and offers no delete); they stop
costing once no new data points arrive.

With `in_cluster`, Prometheus, Loki and Grafana run in the cluster on gp3
volumes: see the on-prem README, "Monitoring".

## Security

- **EKS API:** private endpoint for the nodes, public endpoint for
  `operator_cidr` only. Authentication mode API: the identity running
  Terraform gets an access entry with `AmazonEKSClusterAdminPolicy`, and so do
  `cluster_admin_arns`. No `aws-auth` ConfigMap.
- **No keys:** QoD's role (managers and query pods share the
  `qod-quack-on-demand` service account) reaches the DuckLake bucket and
  nothing else; the collector's role writes to the QoD log groups only; the
  EBS CSI driver has its own. All three are EKS Pod Identity roles that trust
  this cluster only, and only for their own namespace and service account
  (the `kubernetes-namespace` and `kubernetes-service-account` session tags).
  The collector gets `logs:CreateLogStream` and `logs:PutLogEvents` on its two
  log groups and nothing else: the stack creates the groups.
- **Instance metadata:** IMDSv2 only, hop limit 1: no pod reaches a node's
  role. Query pods run user SQL.
- **NetworkPolicies:** enforced by the Amazon VPC CNI network policy agent
  (`enableNetworkPolicy`). The managers reach the API server through the
  `kubernetes` Service ClusterIP on 443 only: the agent filters before
  kube-proxy's DNAT, so that address is what it sees (validated on EKS 1.35).
  Query pods also reach the Pod Identity agent, `169.254.170.23:80`.
  PostgreSQL egress is limited to the VPC.
- **RDS** accepts 5432 from the cluster security group only (nodes and pods).
  QoD uses the RDS master user, which has `CREATEDB` (QoD creates one database
  per tenant) through `rds_superuser`; that is not a true PostgreSQL
  superuser. Its password lives in Terraform state and in the `qod-postgres`
  Secret.
- **NLB:** the in-tree AWS cloud provider creates an internet-facing NLB with
  instance targets, which keeps the client IP for the NetworkPolicy, and
  turns `loadBalancerSourceRanges` into rules on the cluster security group.
  The default Classic LB would hide the client IP and drop every client.

## Teardown

```bash
terraform destroy
```

The module's LoadBalancer Services go first (their NLBs with them), then the
cluster, RDS and the network. A bucket that holds DuckLake files makes the
destroy fail unless `bucket_force_destroy = true`; RDS keeps a final snapshot
only with `db_skip_final_snapshot = false`.

## Tests

`terraform test` runs without AWS credentials (mocked providers).

`tests/smoke.sh` creates the whole stack in your account (about 1 USD per
hour; a run takes about 1 hour), runs the shared cluster checks through the
NLB plus EKS checks (an empty second plan; query nodes on an NVMe RAID0; a
gp3 volume through the EBS CSI driver; pool `bi` placed on the query nodes
with `query_pool_placement`, its query pods signing with Pod Identity and no
key anywhere; DuckLake files in the bucket; CloudWatch logs and metrics),
destroys it and checks nothing of the run is left before it prints `PASS`. Set
`CLIENT_CIDR` to your public address as /32 and `TIER=high_performance` for
S3 Express; its header lists every input.
