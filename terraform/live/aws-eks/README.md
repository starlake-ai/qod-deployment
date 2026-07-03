# quack-on-demand on AWS EKS

Provisions an **EKS cluster** with an instance-store-NVMe managed node group,
managed **RDS PostgreSQL** (DuckLake catalog + `qodstate_*` control plane) and
an **S3** bucket (DuckLake data), then installs the quack-on-demand Helm chart
wired to them. The manager runs `KubernetesQuackBackend` and spawns Quack node
pods on demand. Sized for a TPC-H SF=100 stress test with ~10 concurrent clients.

The EKS sibling of `../aws-single-node`. The chart is consumed from the sibling
app repo at `../../../../quack-on-demand/charts/quack-on-demand`.

## What gets created

| Module | Resources |
|---|---|
| `network` | VPC `10.42.0.0/16`, 2 public + 2 private subnets (2 AZs), IGW, NAT gateway, route tables, EKS subnet tags |
| `eks` | EKS cluster + OIDC provider, IAM roles, launch template (`setup-local-disks raid0`), managed node group (4 x `r6id.4xlarge`) |
| `rds` | RDS PostgreSQL 16 (`db.r6g.large`), database `qod`, private |
| `s3` | DuckLake bucket (private, encrypted) + scoped IAM user + static access key |
| `qod-release` | Namespace, 4 Secrets, a `LimitRange`, and the Helm release (manager Deployment, SA + Role, 2 LoadBalancer Services -> 2 NLBs) |

## Prerequisites

- Terraform >= 1.5, `kubectl`, `helm`, and the AWS CLI.
- AWS credentials with permission to create the above (`aws sts get-caller-identity`).
- The sibling app repo checked out next to this one (for the chart), or set
  `chart_path` to point elsewhere.

## Deploy

```bash
cp terraform.tfvars.example terraform.tfvars   # edit region + operator_cidr
terraform init
terraform plan
terraform apply        # EKS + RDS dominate wall time (~15-20 min)
```

## After apply

```bash
eval "$(terraform output -raw kubeconfig_command)"   # configure kubectl
kubectl -n quack-on-demand get pods                  # manager Running
kubectl -n quack-on-demand get svc                   # NLB hostnames appear after ~1-2 min

REST=$(eval "$(terraform output -raw rest_ui_service)")
curl "http://$REST:20900/health"                     # -> OK
FSQL=$(eval "$(terraform output -raw flightsql_service)")   # FlightSQL NLB host for your client

terraform output -raw admin_password
terraform output -raw api_key
```

- **UI:** `http://<rest-nlb>:20900/ui/` (plain HTTP).
- **FlightSQL:** connect a client to `<flightsql-nlb>:31338` over TLS with
  verification **disabled** (self-signed edge cert).

## Stress test (SF=100, 10 clients)

Drive ~10 concurrent clients, then confirm the node pods spread rather than stack:
```bash
kubectl -n quack-on-demand get pods -o wide          # node pods across all 4 nodes
```
4 x r6id.4xlarge provides ~12 pod slots at the 32Gi default request, which covers
the ~10 SF=100 target with two slots of headroom. If pods stay `Pending` for lack
of capacity, raise `node_count` or move to `r6id.8xlarge`; if they co-schedule
and OOM, raise `node_default_memory`. Spill lands on each node's NVMe (containerd
relocated there by `setup-local-disks`).

## Teardown

The two `type=LoadBalancer` Services cause AWS to create NLBs and attach ENIs to
the VPC. These resources are managed by Kubernetes, not Terraform, so they are not
tracked in the Terraform state. If you run `terraform destroy` without removing them
first, Terraform deletes the Helm release and then races to delete the VPC while
those NLB ENIs are still attached, resulting in a `DependencyViolation` that stalls
the destroy.

**Step 1 - delete the LoadBalancer Services and wait for the NLBs to be removed:**

```bash
kubectl -n quack-on-demand delete svc quack-on-demand quack-on-demand-flightsql
```

Wait approximately 1-2 minutes for AWS to delete the NLBs and detach their ENIs
(watch with `aws ec2 describe-network-interfaces --filters Name=description,Values='*quack*'`
until the list is empty).

**Step 2 - destroy the remaining infrastructure:**

```bash
terraform destroy
```

RDS drops with no final snapshot by default (`db_skip_final_snapshot = true`);
set it to `false` to keep one.

## Notes

- **Instance store required:** `node_instance_types` MUST be an instance-store NVMe
  family (a `d`-suffixed type such as `r6id` or `i4i`). The node launch template
  runs `setup-local-disks raid0` on first boot; on an instance type without NVMe
  instance store the node will fail to bootstrap. This is fail-fast by design.
- **Exposure:** both NLBs are internet-facing and open to `0.0.0.0/0` by design;
  front them with your own controls for real use. Only the EKS API endpoint is
  locked to `operator_cidr`.
- **TLS:** REST/UI is plain HTTP; FlightSQL is TLS with a self-signed cert by
  default (clients connect with verification disabled). To serve a CA-signed
  cert instead, pre-create a Secret in the release namespace and set
  `flightsql_tls_existing_secret` (plus `flightsql_tls_cert_key` /
  `flightsql_tls_key_key` to override the key names). Empty keeps the
  self-signed cert. **Caveat:** the chart declares `flightsql.tls.existingSecret`
  but does not yet mount it, so this pass-through is inert until that chart
  wiring lands (tracked as an app-repo follow-up).
- **Metrics:** defaults to Prometheus (`/metrics` on the REST service). To push
  to CloudWatch instead, set `metrics_sink = "aws"` (optionally
  `metrics_aws_namespace` / `metrics_aws_step_sec`). That provisions an IRSA role
  granting the manager ServiceAccount `cloudwatch:PutMetricData` and binds it via
  the `eks.amazonaws.com/role-arn` annotation. One sink at a time: with `aws` the
  Prometheus `/metrics` endpoint is disabled. Off by default (no IAM created).
- **State:** local and gitignored; it holds generated secrets. Migrate to an S3
  backend for team use.
- **Single manager:** `replicaCount = 1` by design (no active-active yet).
