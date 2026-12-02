# qod-kubernetes

Installs Quack on Demand into a Kubernetes namespace that it creates, secured
by default, with telemetry. Used by every Kubernetes stack in this repository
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
| NetworkPolicy `qod-telemetry-default-deny` | The telemetry namespace admits nothing by default |
| Prometheus, Loki, Grafana with QoD's dashboard, NetworkPolicies `qod-prometheus-ingress`, `qod-loki-ingress` | `telemetry_destination = "in_cluster"` only. Prometheus (9090) and Loki (3100) admit the collector and Grafana only |

## Usage

```hcl
module "qod" {
  source = "../../modules/qod-kubernetes"

  admin_password    = var.admin_password # empty: generated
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

## Network

- In-cluster clients (a notebook, a BI server) reach the managers when their
  pods carry the label `qod.starlake.ai/client=true`. The chart's manager
  policy admits that label on every manager port it lists: Flight SQL
  (31338), Quack (9494) and the REST API and admin UI (20900). The collector
  is admitted on the same three ports; it scrapes 20900 only.
- Load balancer and NodePort Services use `externalTrafficPolicy: Local`, so
  the NetworkPolicy sees the real client IP, as long as the load balancer
  keeps it. With `lb_service_type = "NodePort"` a node port therefore answers
  only on the nodes running a manager. `lb_annotations` go on both Services
  (EKS needs the NLB: its default Classic LB hides the client IP).
- A load balancer that source-NATs every client (OVH MKS Octavia, through the
  cluster's gateway) needs `lb_snat_cidrs`: the client policy admits those
  addresses on Flight SQL and Quack, and the admin policy on 20900 with
  `rest_ui_public`. `loadBalancerSourceRanges` stays
  `flightsql_allowed_cidrs` and `operator_cidr`, and becomes the only client
  filter: the pods no longer tell clients apart, and every load balancer of
  the cluster delivers from the same address.
- `extra_egress` entries with no `cidrs` and no labels open their port to
  every IPv4 address except the instance metadata service (169.254.169.254).
  Any CIDR the module renders that holds that address (the default
  `kube_api.cidrs = ["0.0.0.0/0"]` too) excludes it; only an explicit
  `169.254.169.254/32` entry opens it. Such an entry also gets a second peer,
  every pod in every namespace, because Cilium does not match pods with CIDR
  rules.
- `kube_api.cidrs` should hold both the `kubernetes` endpoint addresses and
  its Service ClusterIP: most policy engines filter after kube-proxy's DNAT
  and see the endpoints, the Amazon VPC CNI agent filters before it and sees
  the ClusterIP (on 443). `terraform/onprem/kubernetes` reads both.
- On Cilium where the API server runs on the cluster's own nodes or on host
  network (kubeadm, k3s with Cilium), `kube_api.cidrs` is an ipBlock rule that
  Cilium does not match against node or host-network IPs: set
  `policy-cidr-match-mode: nodes` (Cilium 1.15+), or allow the managers
  `toEntities: [kube-apiserver]` in a CiliumNetworkPolicy. Managed control
  planes are not affected: on AKS and GKE (Cilium 1.19) the rule matched the
  API server.

## TLS fingerprint

With `tls_mode = "self-signed"` every manager serves one generated
certificate. DuckDB pins its SHA-256 fingerprint:

```bash
terraform output -raw tls_cert_pem | openssl x509 -noout -fingerprint -sha256 | cut -d= -f2
```

```sql
ATTACH 'quack:<lb_address>:9494' AS qod (TYPE quack,
  TOKEN 'tenant=acme&pool=bi&user=admin&password=<password>&superuser=true',
  SSL_FINGERPRINT '<fingerprint>');
```

The calling stack re-exports `tls_cert_pem`. A new certificate changes the
managers' `checksum/tls` pod annotation, which rolls them.

## Outputs

| Output | Value |
| --- | --- |
| `namespace` | Namespace of the managers and query pods |
| `lb_address` | Load balancer address of 31338 and 9494; null until `flightsql_allowed_cidrs` is set, or with NodePort |
| `node_ports` | With NodePort: the node port of each protocol, on the nodes running a manager |
| `admin_ui_command` | `kubectl port-forward` to 20900 |
| `admin_password_command` | Reads the admin password from its Secret |
| `tls_cert_pem` | The managers' certificate (public) |
| `telemetry_namespace` | Namespace of the collector (and Prometheus, Loki, Grafana); null with `none` |
| `grafana_command` | `kubectl port-forward` to Grafana; `in_cluster` only |
| `grafana_password_command` | Reads the Grafana admin password; `in_cluster` only |

## Tests

```bash
terraform init -backend=false
terraform test
```
