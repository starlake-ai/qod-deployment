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
| `eks` | EKS cluster + OIDC provider, IAM roles, launch template (`setup-local-disks raid0`), managed node group (3 x `r6id.4xlarge`) |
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
kubectl -n quack-on-demand get pods -o wide          # node pods across all 3 nodes
```
If pods stay `Pending` for lack of capacity, raise `node_count` or move to
`r6id.8xlarge`; if they co-schedule and OOM, raise `node_default_memory`. Spill
lands on each node's NVMe (containerd relocated there by `setup-local-disks`).

## Teardown

```bash
terraform destroy
```
RDS drops with no final snapshot by default (`db_skip_final_snapshot = true`);
set it to `false` to keep one. The NLBs are removed with the Helm release. If
`destroy` stalls on the VPC, ensure the Services were deleted first (they own
the NLBs and their ENIs).

## Notes

- **Exposure:** both NLBs are internet-facing and open to `0.0.0.0/0` by design;
  front them with your own controls for real use. Only the EKS API endpoint is
  locked to `operator_cidr`.
- **TLS:** REST/UI is plain HTTP; FlightSQL is self-signed. Mounting a CA cert
  via `flightsql.tls.existingSecret` is a follow-up.
- **State:** local and gitignored; it holds generated secrets. Migrate to an S3
  backend for team use.
- **Single manager:** `replicaCount = 1` by design (no active-active yet).
