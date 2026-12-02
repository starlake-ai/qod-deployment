# qod-kubernetes

Installs Quack on Demand into an existing Kubernetes namespace, secured by
default, with telemetry. Used by every Kubernetes stack in this repository
(`terraform/onprem/kubernetes` today; EKS, GKE, AKS and OVH MKS next). It
creates nothing outside the cluster: the calling stack provides PostgreSQL,
the object store and, on a cloud, the identities.

## What it creates

| Object | Purpose |
| --- | --- |
| Namespace `qod` | Pod Security `enforce: baseline`, `warn: restricted` |
| Secrets `qod-admin`, `qod-postgres`, `qod-s3`, `qod-tls` | Referenced by name from the Helm values, never inlined |
| LimitRange `qod-query-defaults` | Default requests for QoD's query pods, which declare none |
| Helm release `qod` | The published QoD chart, `manager_replicas` managers, TLS on Flight SQL and Quack, the chart's NetworkPolicies on |
| Services `qod-client`, `qod-admin-ui` | Only when `flightsql_allowed_cidrs` / `rest_ui_public` ask for them, each with its own source ranges |
| NetworkPolicies `qod-client-ingress`, `qod-admin-ingress`, `qod-manager-egress` | Per-port ingress, and the manager's egress to the Kubernetes API and `extra_egress` |
| Namespace `qod-telemetry` and the `qod-otel` collector DaemonSet | Unless `telemetry_destination = "none"` |
| Prometheus, Loki, Grafana with QoD's dashboard | `telemetry_destination = "in_cluster"` only |

## Usage

```hcl
module "qod" {
  source = "../../modules/qod-kubernetes"

  postgres          = { host = "pg.example.internal", user = "qod" }
  postgres_password = var.pg_password
  data_path         = "s3://my-bucket/qod"
  s3                = { endpoint = "https://s3.example.com" }
  s3_access_key     = var.s3_access_key
  s3_secret_key     = var.s3_secret_key

  flightsql_allowed_cidrs = ["198.51.100.0/24"]
  telemetry_destination   = "in_cluster"
}
```

In-cluster clients (a notebook, a BI server) reach the managers when their
pods carry the label `qod.starlake.ai/client=true`.

## Tests

```bash
terraform init -backend=false
terraform test
```
