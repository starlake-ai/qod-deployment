# qod-kubernetes

Installs Quack on Demand into a Kubernetes namespace that it creates, secured
by default, with telemetry. Used by every Kubernetes stack in this repository:
`terraform/onprem/kubernetes`, `terraform/aws/kubernetes` (EKS),
`terraform/gcp/kubernetes` (GKE), `terraform/azure/kubernetes` (AKS) and
`terraform/ovhcloud/kubernetes` (OVH MKS). It
creates nothing outside the cluster: the calling stack provides PostgreSQL,
the object store and, on a cloud, the identities, which it binds to the
`service_account` and `collector_service_account` outputs.

## Architecture

The module installs everything inside the cluster. The calling stack brings
the PostgreSQL catalog, the object store and any cloud identity. Clients
reach the managers through the `qod-client` Service, and each arrow labeled
"allow" is a NetworkPolicy rule: anything without an arrow is denied. The
managers start the query pods through the Kubernetes API, and one collector
per node ships metrics and logs to `telemetry_destination`.

```mermaid
flowchart LR
  client(["Clients<br/>flightsql_allowed_cidrs"])
  incl(["In-cluster clients<br/>label qod.starlake.ai/client=true"])
  operator(["Operator"])
  subgraph cluster["Kubernetes cluster"]
    kapi["Kubernetes API"]
    subgraph ns["Namespace qod (Pod Security baseline)"]
      svcc["Service qod-client<br/>LoadBalancer or NodePort"]
      svca["Service qod-admin-ui<br/>only with rest_ui_public"]
      mgr["Managers<br/>Helm release qod, manager_replicas"]
      qp["Query pods<br/>started by the managers"]
    end
    subgraph tns["Namespace #lt;ns#gt;-telemetry (default deny)"]
      otel["qod-otel collector<br/>DaemonSet"]
      prom["Prometheus :9090"]
      loki["Loki :3100"]
      graf["Grafana"]
    end
  end
  pg[("PostgreSQL catalog<br/>from the stack")]
  obj[("Object store<br/>S3, GCS or Azure Blob")]
  cloud["Cloud or remote backend<br/>CloudWatch, Google Cloud, Azure Monitor,<br/>OTLP, remote write, Logs Data Platform"]

  client -->|"31338 Flight SQL, 9494 Quack TLS<br/>loadBalancerSourceRanges"| svcc
  svcc -->|"allow: qod-client-ingress"| mgr
  operator -->|"20900, operator_cidr"| svca
  svca -->|"allow: qod-admin-ingress"| mgr
  operator -->|"20900 kubectl port-forward"| mgr
  incl -->|"allow: 31338, 9494, 20900<br/>chart policy"| mgr
  mgr -->|"allow: qod-manager-egress<br/>kube_api, 443 or 6443"| kapi
  mgr -->|"allow: 8080"| qp
  mgr -->|"allow: 5432<br/>postgres.cidr"| pg
  qp -->|"allow: 5432<br/>postgres.cidr"| pg
  qp -->|"allow: 443<br/>object_store_cidrs"| obj
  otel -.->|"scrape /metrics 20900"| mgr
  otel -.->|"kubelet stats, pod logs"| qp
  otel -.->|"in_cluster, ovh"| prom
  otel -.->|"in_cluster, ovh without LDP"| loki
  graf -.-> prom
  graf -.-> loki
  otel -.->|"other destinations"| cloud
```

## What it creates

| Object | Purpose |
| --- | --- |
| Namespace `qod` | Pod Security `enforce: baseline`, `warn: restricted` |
| Secrets `qod-admin`, `qod-postgres`, `qod-s3`, `qod-tls` | Referenced by name from the Helm values, never inlined. `qod-s3` only with static S3 keys |
| LimitRange `qod-query-defaults` | Default requests for QoD's query pods, which declare none |
| Helm release `qod` | The published QoD chart, `manager_replicas` managers, TLS on Flight SQL and Quack, the chart's NetworkPolicies on |
| Services `qod-client`, `qod-admin-ui` | Only when `flightsql_allowed_cidrs` / `rest_ui_public` ask for them, each with its own source ranges |
| NetworkPolicies `qod-client-ingress`, `qod-admin-ingress`, `qod-manager-egress` | Per-port ingress, and the manager's egress to the Kubernetes API and `extra_egress` |
| Namespace `qod-telemetry` and the `qod-otel` collector DaemonSet | Unless `telemetry_destination = "none"` |
| Secret `qod-telemetry-auth` | Tokens, passwords and connection strings of the telemetry destination, read by the collector as environment variables |
| NetworkPolicy `qod-telemetry-default-deny` | The telemetry namespace admits nothing by default |
| Prometheus and Grafana with QoD's dashboard, NetworkPolicy `qod-prometheus-ingress` | `in_cluster` and `ovh`. Prometheus (9090) admits the collector and Grafana only |
| Loki, NetworkPolicy `qod-loki-ingress` | `in_cluster`, and `ovh` without `telemetry_ldp`. Loki (3100) admits the collector and Grafana only |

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

## Object storage

Set exactly one of `s3` and `azure`; `data_path` must match it.

| Store | `data_path` | Inputs |
| --- | --- | --- |
| S3 or S3-compatible, static keys | `s3://<bucket>/<prefix>` | `s3`, `s3_access_key`, `s3_secret_key` (and `s3_static_credentials = true` when the keys are created in the same apply) |
| S3 with a pod identity (EKS Pod Identity, IRSA) | `s3://<bucket>/<prefix>` | `s3` without keys. The query pods share the `service_account` output: bind the identity there |
| S3 Express One Zone | `s3://<bucket>--<az-id>--x-s3/<prefix>/` (trailing `/`) | `s3 = { endpoint = "s3express-<az-id>.<region>.amazonaws.com", region = "<region>", url_style = "vhost" }`. The role needs `s3express:CreateSession` on the bucket |
| Google Cloud Storage | `s3://<bucket>/<prefix>` (never `gs://`) | `s3 = { endpoint = "storage.googleapis.com", region = "auto", url_style = "path" }` and HMAC keys |
| Azure Blob, AKS Workload Identity | `az://<container>/<prefix>/` (also `azure://`, `abfss://`) | `azure = { account_name, client_id }` |

- Without static keys the chart drops every `QOD_S3_*` setting. The module
  passes the endpoint, region, URL style and TLS flag as manager env
  instead; the manager forwards them to every query pod it starts, whose
  credential chain then signs.
- With `azure`, the chart signs through the `workload_identity` credential
  chain, and the module adds `azure.workload.identity/client-id` to the
  service account. The identity needs a federated credential for
  `system:serviceaccount:<service_account.namespace>:<service_account.name>`
  and "Storage Blob Data Contributor" on the container.
- The query pods share the managers' service account, and they run user
  SQL: grant its identity the object store and nothing else.
- `manager_env` adds environment variables to the managers, for QoD settings
  the module does not model (`PG_ADMIN_DB` when the server's maintenance
  database is not `postgres`). They are set on the managers only, and QoD
  does not forward them to its query pods. But the managers' `QOD_K8S_*`,
  `QOD_NODE_*` and `QOD_AUTHZ_*` settings shape the query pods they start:
  the manager re-emits `QOD_NODE_ALLOW_COMMUNITY_EXTENSIONS`,
  `QOD_NODE_ALLOW_UNSIGNED_EXTENSIONS`, `QOD_NODE_AUTOINSTALL_KNOWN_EXTENSIONS`,
  `QOD_NODE_ALLOW_LOCAL_FILES`, `QOD_AUTHZ_DECIDE_TIMEOUT_MS` and
  `QOD_AUTHZ_CACHE_ENTRIES` to every query pod, and unsigned or community
  extensions let user SQL run native code under the query pods' identity.
  Refused:
  - every variable the chart sets on the manager container (`JAVA_OPTS`
    excepted: the chart lets `env` replace it), among them the `QOD_S3_*`,
    `QOD_AZURE_*` and `QOD_PG_*` settings and `QOD_K8S_IMAGE`,
    `QOD_K8S_NAMESPACE`, `QOD_K8S_SERVICE_ACCOUNT` and
    `QOD_K8S_AZURE_WORKLOAD_IDENTITY` (the full list is `chart_env_names` in
    `release.tf`);
  - `QOD_K8S_QUACK_PORT`, `QOD_K8S_POD_LABEL` and `QOD_K8S_RUN_AS_USER`,
    which the chart leaves at QoD's defaults and the module relies on: the
    query pods' NetworkPolicies admit 8080 only, the chart's node policy
    selects `managed-by: quack-on-demand`, and Pod Security admits the query
    pods' security context;
  - `QOD_K8S_SERVICE_TYPE` and `QOD_POD_TEMPLATE_ENABLED` (isolation: query
    pods behind a LoadBalancer or NodePort, raw pod templates with sidecars,
    Secret volumes and service account tokens);
  - `QOD_AZURE_CONNECTION_STRING`, `QOD_GCS_KEY_ID` and `QOD_GCS_SECRET`
    (store credentials `s3` and `azure` own);
  - `PROXY_PORT`, `PROXY_HOST`, `QOD_QUACK_PORT`, `QOD_QUACK_HOST`,
    `QOD_ON_DEMAND_PORT` and `QOD_ON_DEMAND_HOST` (ports and binds the module
    relies on);
  - `QOD_PG_EMBEDDED`, `QOD_PG_EMBEDDED_PORT` and `QOD_PG_EMBEDDED_DATA_DIR`
    (they bypass `postgres`), and `QOD_CONFIG_FILE` (it bypasses this list);
  - any name containing `PASSWORD`, `SECRET`, `TOKEN`, `PRIVATE`, `APIKEY` or
    `API_KEY`, `ACCESS_KEY`, `CONNECTION_STRING` or `JWT`, case-insensitive.

  The refusal list guards against accidents, not against a determined
  operator, because `JAVA_OPTS` can set any config through
  `-Dquack-on-demand.*`.

  Values are not secret: they land in Helm values.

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
- `postgres.cidr` narrows the managers' and query pods' PostgreSQL egress to
  one range (the database's subnet or its address as /32); without it the
  port is open to every address. `object_store_cidrs` narrows the query pods'
  443 egress the same way; with `azure`, include Entra ID, where the query
  pods fetch their token.
- `extra_egress` entries with no `cidrs` and no labels open their port to
  every IPv4 address except the instance metadata service (169.254.169.254).
  Any CIDR the module renders that holds that address (the default
  `kube_api.cidrs = ["0.0.0.0/0"]` too) excludes it; only an explicit
  `169.254.169.254/32` entry opens it. Such an entry also gets a second peer,
  every pod in every namespace, because Cilium does not match pods with CIDR
  rules. EKS Pod Identity needs `{ port = 80, cidrs = ["169.254.170.23/32"] }`
  for the query pods' credentials.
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

## Telemetry

QoD keeps its `prometheus` sink everywhere: one collector DaemonSet scrapes
the managers' `/metrics`, reads the kubelet's stats of the QoD namespace's
pods and tails their logs, then ships them to `telemetry_destination`.

| `telemetry_destination` | Metrics | Logs | Settings | The collector signs with |
| --- | --- | --- | --- | --- |
| `in_cluster` | Prometheus in the cluster | Loki in the cluster | | |
| `otlp` | OTLP/HTTP | OTLP/HTTP | `telemetry_otlp`, `telemetry_otlp_headers` | the headers |
| `remote_write` | Prometheus remote write | Loki, optional | `telemetry_remote_write`, passwords | basic auth |
| `cloudwatch` | CloudWatch EMF, namespace `metrics_namespace`, log group `<log_group>/metrics` | CloudWatch Logs `log_group` (default `/qod/<namespace>`), one stream per pod | `telemetry_cloudwatch` | the default AWS chain (Pod Identity) |
| `google_cloud` | Managed Service for Prometheus | Cloud Logging, log `qod` | `telemetry_google_cloud` | Application Default Credentials (Workload Identity) |
| `azure_monitor` | Azure Monitor workspace (remote write) | Application Insights | `telemetry_azure_monitor`, `telemetry_app_insights_connection_string` | `azure_auth`, Workload Identity |
| `ovh` | Prometheus in the cluster | Logs Data Platform (RFC 5424 over TLS) with `telemetry_ldp`, else Loki in the cluster | `telemetry_ldp`, `telemetry_ldp_token` | the stream token |
| `none` | nothing installed; `/metrics` stays scrapeable | nothing | | |

- Tokens, passwords and the Application Insights connection string live in
  the `qod-telemetry-auth` Secret, never in Helm values.
- Bind the cloud identity to `collector_service_account`, never to
  `service_account`: the query pods share that one.
  - `cloudwatch`: both log groups, `log_group` and `<log_group>/metrics`,
    must exist before the collector starts. Create them in the stack, with
    their retention, so destroy removes them; the exporters set no
    retention. The role of the Pod
    Identity association then needs `logs:CreateLogStream`,
    `logs:PutLogEvents`, `logs:DescribeLogGroups` and
    `logs:DescribeLogStreams` on both, and no `logs:CreateLogGroup` (an
    exporter creates a missing group only when its role may).
  - `cloudwatch` cost: every distinct dimension set is a billed custom
    metric, and every EMF event billed log ingestion. CloudWatch receives an
    allow-list of series only (`local.cw_qod_declarations`,
    `local.cw_kubelet_declarations` in `telemetry.tf`), each with the
    dimensions QoD tags it with: statements by tenant, pool and status;
    statement duration and routing load by tenant and pool; routing
    decisions, tables and placements by tenant, pool and outcome or result;
    maintenance runs, duration and reclaimed bytes by tenant and database;
    node health, draining, in-flight, latency, DuckDB memory and spill, and
    pool sizes by tenant, pool and role (never the node id); Flight SQL
    sessions, JVM threads, GC pauses and uptime by manager pod, JVM memory
    by pod and area; and the CPU usage and memory working set of each QoD
    pod. A `filter/cloudwatch` processor drops every other series before
    the exporters, so it writes no EMF event either; other labels stay in
    the event only, and `NoDimensionRollup` adds no rolled-up copies. To
    send a series, add it to those declarations.
  - `google_cloud`: `roles/monitoring.metricWriter` and
    `roles/logging.logWriter`, bound to the Kubernetes service account
    directly, or to a Google service account named by
    `telemetry_service_account_annotations`
    (`iam.gke.io/gcp-service-account`).
  - `azure_monitor`: a federated credential for the collector's service
    account on the identity `client_id`, which holds Monitoring Metrics
    Publisher on the workspace's data collection rule and on Application
    Insights. The module adds the client-id annotation and the
    `azure.workload.identity/use` pod label.
- `telemetry_service_account_annotations` and `telemetry_pod_labels` add
  annotations to the collector's service account and labels to its pods.
- With `ovh` and Logs Data Platform, Grafana has the Prometheus data source
  only.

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
| `service_account` | `{ namespace, name }` of the managers' service account (`qod-quack-on-demand`), which the query pods share. Built from `namespace` and constants only: known at plan time, and free of any dependency on resources or annotations, so a stack can bind identities to it and still list those bindings in the module's `depends_on` |
| `collector_service_account` | `{ namespace, name }` of the collector's service account (`qod-otel-opentelemetry-collector`); null with `none`. Built from `namespace`, `telemetry_namespace`, `telemetry_destination` and constants, like `service_account` |
| `lb_address` | Load balancer address of 31338 and 9494; null until `flightsql_allowed_cidrs` is set, or with NodePort |
| `node_ports` | With NodePort: the node port of each protocol, on the nodes running a manager |
| `admin_ui_command` | `kubectl port-forward` to 20900 |
| `admin_password_command` | Reads the admin password from its Secret |
| `tls_cert_pem` | The managers' certificate (public) |
| `telemetry_namespace` | Namespace of the collector (and Prometheus, Loki, Grafana); null with `none` |
| `grafana_command` | `kubectl port-forward` to Grafana; `in_cluster` and `ovh` only |
| `grafana_password_command` | Reads the Grafana admin password; `in_cluster` and `ovh` only |

## Tests

```bash
terraform init -backend=false
terraform test
```

`tests/unknown-cidr/` and `tests/unknown-annotations/` are harnesses for one
run each. The first calls the module with `kube_api.cidrs`, `postgres.cidr`
and `extra_egress` CIDRs that stay unknown until apply, as a cloud stack's
private API endpoint or database address does: the plan must succeed. The
second gives both annotation inputs values unknown until apply: the
`service_account` and `collector_service_account` outputs must still be
known at plan.

`tests/validate-collector.sh` renders every telemetry destination's
collector config through the real chart and checks it with the real
`otelcol-contrib validate` (needs helm and docker).

## Smoke-test library

`tests/smoke-lib.sh` holds the live cluster checks every stack's smoke test
shares. It defines functions only: the calling script owns the order of the
checks, its apply, its teardown and its EXIT trap.
`terraform/onprem/kubernetes/tests/smoke-cluster.sh` is the reference.

- The caller runs under `set -euo pipefail` and calls every check as a plain
  command, never inside `if`, `while`, `!` or a `||` / `&&` list: most
  checks end on a bare test or pipeline and rely on errexit to stop the run,
  and bash turns errexit off inside a condition, so a failed check would
  pass there. `fail` exits the script. `smoke_allow_list` turns errexit off
  around the one DuckDB call that must fail and leaves it on when it
  returns.
- The caller sets `REPO`, `WORK`, `TF` (array), `VARFILES` (array),
  `READY_TIMEOUT`, `DUCKDB` (exported), `STACK_NAMESPACES` and `KUBECONFIG`;
  optionally `NS` and `TNS` (default `qod`, `qod-telemetry`) and `LB_HOST`.
  For `smoke_allow_list` it defines `apply_allowed CIDR`, or `write_vars
  CIDR` and lets the library apply.
- Besides the variables listed below, the library sets `PIDS` (background
  port-forwards), `PF` (the REST port-forward of `smoke_flightsql` and
  `smoke_sql`), `REST_PORT`, `PROM_PORT`, `LOKI_PORT` and `GRAFANA_PORT`.
  Every check prints a `==> ` step line, except `smoke_read_credentials` and
  `smoke_sql`.
- Inputs: `smoke_require_kubeconfig`, `smoke_require_fresh_cluster` (sets
  `CONTEXT`), `smoke_check_tfvars FILE STACK_DIR [OWNED_KEY...]`,
  `smoke_copy_tree PATH...` (the stack first).
- Checks: `smoke_managers_ready` (sets `REPLICAS`),
  `smoke_api_egress endpoints|clusterip|skip` (`endpoints`: on-prem, GKE,
  OVH MKS; `clusterip`: EKS; `skip`: AKS, which keeps the default
  `kube_api`, and only checks that IMDS stays excluded: it fails when the
  policy has no egress rule, when its API rule has no `to` (every
  destination) or no ipBlock peer, when that rule opens
  `169.254.169.254/32`, and when a CIDR holding that address does not list
  it in `except`),
  `smoke_read_credentials` (sets
  `ADMIN_PASSWORD`, `FPR`), `smoke_lb_annotations [EXPR]`,
  `smoke_lb_address` (sets `LB`), `smoke_client_lb` (both),
  `smoke_tenant_pool` (sets `POD`), `smoke_flightsql`, `smoke_sql SQL`,
  `smoke_quack_tls`, `smoke_failover`, `smoke_pod_security`,
  `smoke_allow_list`.
- `in_cluster` and `ovh` only: `smoke_in_cluster_telemetry_checks
  [loki|ldp]`, which runs `smoke_in_cluster_telemetry [metrics]`,
  `smoke_grafana_datasources [UID...]` and `smoke_telemetry_probe` in that
  order; each stays callable alone. Cloud destinations, and LDP, are
  checked by the stack with its cloud CLI.
- Teardown helpers: `stack_leftovers`, `smoke_wait_no_leftovers` (sets
  `LEFT`), `explain_stuck_lbs`, `stop_forwards`. Without `STACK_NAMESPACES`
  both report `?` and fail: an empty listing never counts as gone. A cloud stack runs
  `stop_forwards`, destroys `-target=module.qod` first, waits with
  `smoke_wait_no_leftovers` (and `explain_stuck_lbs` on what is left), so
  the load balancers and disks go while the cluster still runs, then
  destroys the rest and proves the cloud side empty with its CLI.
