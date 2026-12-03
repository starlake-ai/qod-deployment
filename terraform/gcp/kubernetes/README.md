# QoD on Google Kubernetes Engine (GKE)

Creates a GKE cluster and everything QoD needs around it in one
`terraform apply`, then installs Quack on Demand with the shared
[`qod-kubernetes`](../../modules/qod-kubernetes/) module.

## Architecture

Clients reach the managers through a passthrough load balancer on 31338 and
9494, from `flightsql_allowed_cidrs` only. The operator uses the GKE API and
port-forwards 20900, unless `rest_ui_public` adds a second load balancer.
Query pods run on the tainted local SSD pool and read GCS with the HMAC key,
through Anywhere Cache with `high_performance`. Only the collector has a
Google identity (Workload Identity): it ships to Cloud Monitoring and Cloud
Logging.

![QoD on GKE: clients reach the managers through the qod-client passthrough load balancer on 31338 and 9494, the operator uses the GKE API from api_authorized_cidrs, managers create query pods and call them on 8080, query pods on the local SSD pool read GCS through the S3 XML API and optional Anywhere Cache, both use Cloud SQL through Private Service Access, and the OTel Collector ships to Cloud Monitoring and Cloud Logging with Workload Identity](architecture.svg)

```
   clients (flightsql_allowed_cidrs)                  you (operator_cidr)
          | 31338 Flight SQL, 9494 quack:                  | Kubernetes API, port-forward 20900
   +------v------------------------------------------------v------------+
   | VPC <name>-vpc (private nodes, Cloud NAT, Private Google Access)    |
   |   GKE Standard, zonal, Dataplane V2, Workload Identity             |
   |     system pool   2 x e2-standard-4: 2 managers (HA)               |
   |     query pool    1 x c3-standard-4-lssd (local SSD): query pods   |
   |     every node    OTel Collector (DaemonSet)                       |
   |   Private Service Access peering to Cloud SQL PostgreSQL 16        |
   |     (private IP, in a Google-managed network outside the VPC)      |
   +-----------------------------+--------------------------------------+
                                 | S3 XML API + HMAC key   | metrics, logs
                 GCS bucket (+ Anywhere Cache)    Cloud Monitoring, Cloud Logging
```

## What it creates

- A VPC with one subnet (nodes, plus named ranges for Pods and Services),
  Cloud NAT for image pulls from ghcr.io and Docker Hub, Private Google Access
  for GCS and Google's APIs, and a Private Service Access peering for Cloud SQL.
- A zonal GKE Standard cluster: Dataplane V2 (NetworkPolicy enforced),
  Workload Identity, private nodes, and a public control-plane endpoint that
  only `operator_cidr` and `api_authorized_cidrs` reach.
- A system node pool and a query node pool on a machine type with local SSD,
  tainted `qod.starlake.ai/query=true:NoSchedule` and labelled
  `qod.starlake.ai/pool=query`. Its container layers and `emptyDir` volumes
  (where query pods spill) are on the local SSD.
- Cloud SQL for PostgreSQL 16 with a private IP only and TLS required.
- A GCS bucket, a service account allowed on that bucket only, and an HMAC
  key for it. QoD reads and writes the bucket through GCS's S3-compatible XML
  API.
- With `object_storage_tier = "high_performance"`, an Anywhere Cache in the
  query pool's zone.
- With `telemetry_destination = "google_cloud"` (the default), the
  OpenTelemetry Collector ships QoD's metrics to Cloud Monitoring (Managed
  Service for Prometheus) and its logs to Cloud Logging.

## Prerequisites

- A Google Cloud project with billing. The stack enables the APIs it needs
  (Compute, Kubernetes Engine, Cloud SQL Admin, Service Networking, Storage,
  IAM, Monitoring, Logging) and leaves them on at destroy. The project needs
  no default VPC.
- Rights to create all of the above, including project IAM bindings (Owner,
  or Editor plus Project IAM Admin).
- Quota in the zone: 4 C3 vCPUs and 375 GB of local SSD per query node
  (`C3_CPUS`, `LOCAL_SSD_TOTAL_GB`), 8 E2 vCPUs for the system pool.
- `gcloud` with `gke-gcloud-auth-plugin`
  (`gcloud components install gke-gcloud-auth-plugin`), logged in twice:
  `gcloud auth login` for gcloud and `gcloud auth application-default login`
  for Terraform.
- Run Terraform from an address inside `operator_cidr` (or
  `api_authorized_cidrs`): Terraform installs QoD through the cluster's API.
- Terraform 1.12+.

## Deploy

```bash
cd terraform/gcp/kubernetes
cp terraform.tfvars.example terraform.tfvars   # set project, operator_cidr, flightsql_allowed_cidrs
terraform init
terraform apply                                # about 20 minutes (Cloud SQL is the slowest)
eval "$(terraform output -raw kubeconfig_command)"   # writes ./kubeconfig, not ~/.kube/config
export KUBECONFIG=$PWD/kubeconfig
kubectl -n qod get pods
```

The first use (admin UI, tenant, database, pool, Flight SQL and DuckDB
clients) is the same as on any cluster: see
[First use](../../onprem/kubernetes/README.md#first-use).

## Query nodes

Query pods run on the system pool until a pool is placed on the query nodes.
Pin each pool through its cohort placement:

```bash
terraform output -raw query_pool_placement      # the placement block
POD=$(kubectl -n qod get pod -l app.kubernetes.io/name=quack-on-demand -o jsonpath='{.items[0].metadata.name}')
kubectl -n qod exec "$POD" -- qod manifest export > manifest.yaml
# under the pool, add:
#   cohorts:
#     - placement: <the block above>
#       distribution: { writeonly: 0, readonly: 0, dual: 1 }
kubectl -n qod exec -i "$POD" -- qod manifest import - < manifest.yaml
```

The default `c3-standard-4-lssd` (4 vCPU, 16 GB, one 375 GiB SSD) is the
smallest C3 with local SSD, enough for one query pod with the default 8 GiB.
For real workloads pick more memory per node: `c4-highmem-8-lssd` (62 GB,
1 SSD, boots from Hyperdisk, chosen automatically), `c3d-highmem-8-lssd`
(64 GB, 1 SSD) or `n2-highmem-16` with `query_local_ssd_count = 2`. Set
`query_local_ssd_count` to the count the `-lssd` type carries. Query pods
declare no `ephemeral-storage` request, so the scheduler does not count the
SSD: size `query_default_memory` and the pool so the spill fits.

## Storage

QoD reaches the bucket as S3: `data_path = "s3://<bucket>/qod/"`, endpoint
`storage.googleapis.com`, region `auto` (GCS accepts any region in a SigV4
scope), path-style URLs, the HMAC key of the bucket's service account. Not
`gs://`: chart 0.16.1 passes the key to QoD only for an `s3://` path. A
database's data sits at the bucket root next to `qod/`, which is why the
service account holds `roles/storage.objectAdmin` on the whole bucket.

The HMAC key is in the Terraform state (Google returns its secret once) and
in the `qod-s3` Secret. Keyless access is not possible with QoD 0.16.1: DuckDB
2.0's httpfs signs GCS requests with HMAC keys only, and the query pods would
share any Google identity given to QoD.

### Warm queries on GCS

QoD 0.16.1 opens every query node with DuckDB's external file cache off, so a
query pod reads the Parquet files again on every query. On GCS a second
reason adds to it: GCS answers authenticated reads with
`Cache-Control: private, max-age=0`, which DuckDB 2.0 treats as not reusable
unless the cache setting is set explicitly
([duckdb-httpfs#504](https://github.com/duckdb/duckdb-httpfs/issues/504)).
To keep what a node has read in its memory, set it in each pool's initSql:

```sql
SET enable_external_file_cache = true;
```

```bash
# The qod CLI keeps its session in the pod: log in there first (First use).
echo "$ADMIN_PASSWORD" | kubectl -n qod exec -i "$POD" -- qod login --url http://127.0.0.1:20900 --password-stdin
kubectl -n qod exec "$POD" -- qod pool set-init-sql --tenant acme --db acme_lake --pool bi \
  --init-sql 'SET enable_external_file_cache = true;'
```

Measured (3 reads of a 3-million-row table): with the setting, on a
`c3-standard-4-lssd` query node, 1165, 808 and 839 ms and 50 cache entries;
without it, on an `e2-standard-4` system node, 1498, 1187 and 1089 ms and no
entry. The machines differ, so take the gap as a rough indication.

- Only a superuser can set it: QoD refuses it in a tenant admin's initSql.
- It takes effect on the pool's next node spawn.
- The cache is node-wide and keyed by file path. QoD turns it off because
  one session could then be served bytes that another session's keys
  fetched. Turn it on for pools whose users read the bucket through QoD's own
  key, not for pools where users bring their own storage credentials.

### `high_performance`: Anywhere Cache

`object_storage_tier = "high_performance"` adds an Anywhere Cache (Google now
calls it Rapid Cache) on the bucket, in the query pool's zone: reads from that
zone are served from SSD capacity next to the nodes, writes still go to the
bucket. Before choosing it:

- **Creation can take up to 48 hours.** Google creates the cache when it has
  capacity in the zone. `terraform apply` waits `anywhere_cache_create_timeout`
  (default 240 minutes). If it times out, Google keeps creating the cache but
  Terraform does not record it: import it once it is running, then apply again:

  ```bash
  gcloud storage buckets anywhere-caches describe "$(terraform output -raw ducklake_bucket)/$(terraform output -raw zone)"
  terraform import 'google_storage_anywhere_cache.query[0]' "b/$(terraform output -raw ducklake_bucket)/anywhereCaches/$(terraform output -raw zone)"
  ```

- **The bucket cannot be deleted while it has a cache**, and a deleted cache
  lingers, disabled, for Google's 1-hour grace period, which ran longer
  when measured live in europe-west1-b: one cache still blocked the bucket's
  delete 61m52s after it was disabled and freed it by 65m02s; another still
  blocked it at 65m00s and was gone between 65m34s and 65m50s; a third was
  gone between 65m30s and 65m46s. `terraform destroy` therefore waits 75
  minutes (4500 s) between the cache and the bucket, which was enough in the
  live run. If the bucket delete still fails with "Error trying to
  delete bucket ... without `force_destroy` set to true" on an empty bucket,
  the cache is still there: check with
  `gcloud storage buckets anywhere-caches list gs://<bucket>` and run
  `terraform destroy` again once it lists nothing.
- **Cost:** cache storage (about $0.09 per GiB-month), ingest ($0.0032 per GiB)
  and operations, on top of the bucket. Within one region Google's stated
  gain is bandwidth and latency, not egress. Check current prices on the
  [Cloud Storage pricing](https://cloud.google.com/storage/pricing) page.
- Google documents the cache as transparent to applications but does not name
  the XML API or HMAC keys. Measured live: the cache serves QoD's reads
  (`anywhere_cache_hit=true` on `ReadObject`); no speed-up was measured at the
  tested size. See Status.
- Rapid Bucket (zonal buckets) is not offered: it refuses HMAC keys and XML
  multipart uploads, which DuckDB needs.

## Monitoring

With `google_cloud`:

- **Metrics:** Cloud Monitoring, Metrics Explorer, PromQL, starting from the
  query `terraform output -raw metrics_query` prints. Managed Service for
  Prometheus refuses a selector without an exact metric name (`{job="quack-on-demand"}`
  alone fails with "series selector must specify an exact metric name"):
  replace `process_uptime_seconds` by the series you want, for example
  `pool_nodes`, `node_in_flight` or `flightsql_sessions_active`.
- **Logs:** `eval "$(terraform output -raw logs_command)"`, or Logs Explorer
  with `logName="projects/<project>/logs/qod" AND resource.labels.namespace_name="qod"`.
  The collector writes to the log `qod`; GKE's own events for the namespace
  are in `logs/events`.
- GKE's own agent ships system logs only (`SYSTEM_COMPONENTS`): QoD's logs
  reach Cloud Logging once, through the collector.
- The collector's Kubernetes service account holds
  `roles/monitoring.metricWriter` and `roles/logging.logWriter` through direct
  principal IAM (`terraform output collector_principal`). If your
  organization's policy refuses `principal://` members, bind those roles to a
  Google service account instead, allow the collector to impersonate it
  (`roles/iam.workloadIdentityUser`), and pass
  `telemetry_service_account_annotations = { "iam.gke.io/gcp-service-account" = "<gsa email>" }`
  to the module.
- That principal names the project's workload identity pool, the namespace
  and the Kubernetes service account, not the cluster. Two stacks in one
  project with the same `namespace` therefore share one principal and the
  same two bindings, and destroying one stack removes the bindings, so the
  other's collector loses its telemetry roles. Give each stack in a project
  its own `namespace` (the collector's is `<namespace>-telemetry`).

`in_cluster` installs Prometheus, Loki and Grafana in the cluster on
`standard-rwo` volumes (see the on-prem README's Monitoring); `otlp`,
`remote_write` and `none` behave as there.

## Security

- **Kubernetes API:** private nodes; the public endpoint answers
  `operator_cidr` and `api_authorized_cidrs` only (Google's own public ranges
  are refused too). The managers reach the API at the control plane's private
  endpoint and the `kubernetes` ClusterIP, on 443 only.
- **Identities:** pods see the GKE metadata server, never the node's service
  account, which itself holds only `roles/container.defaultNodeServiceAccount`.
  Only the collector has a Google identity. QoD's Kubernetes service account,
  which query pods share and which run user SQL, has none: GCS access is the
  bucket-scoped HMAC key, and query pods never reach the metadata server.
- **Catalog:** Cloud SQL has no public IP and requires TLS. The managers' and
  query pods' egress on 5432 is narrowed to the instance's private IP. The
  `qod` user is in `cloudsqlsuperuser` (CREATEDB and CREATEROLE, never
  SUPERUSER).
- **Clients:** nothing is reachable from outside until
  `flightsql_allowed_cidrs` is set. GKE turns the Services'
  `loadBalancerSourceRanges` into `k8s-fw-*` firewall rules (allow the ranges,
  deny the rest) within about 15 seconds, and the load balancer keeps the
  client IP for the NetworkPolicy.
- Everything else (TLS, NetworkPolicies, Secrets, rotation) is as described in
  the on-prem README's [Security](../../onprem/kubernetes/README.md#security).
  The Terraform state holds the HMAC secret and every generated password:
  keep it local and out of Git, or in an encrypted remote backend.

## Notes

- **Kubernetes API egress:** the managers' NetworkPolicy allows the control
  plane's private endpoint (read from the cluster at apply time) and the
  `kubernetes` ClusterIP (the first address of `services_cidr`). Dataplane V2
  matches an ipBlock rule against the private endpoint (tested). If GKE ever
  returns no private endpoint, the apply stops before installing QoD.
- The cluster has no default node pool, which needs GKE 1.36.4-gke.1469000 or
  later: the `REGULAR` channel served 1.36.4-gke.2377000 on 2026-12-02. On an
  older version the create fails; use the `RAPID` channel or wait.
- Pod Security: the `qod` namespace enforces `baseline`; chart 0.16.1's
  manager pods set no `seccompProfile`, which `restricted` requires.
- The Terraform providers reach the cluster with a one-hour access token: an
  apply that waits long for an Anywhere Cache may need a second
  `terraform apply` for the Kubernetes resources.

## Teardown

```bash
terraform apply -var deletion_protection=false     # the cluster and Cloud SQL
eval "$(terraform output -raw empty_bucket_command)"   # deletes every DuckLake file
terraform destroy -var deletion_protection=false
```

The QoD release and its load balancers go first, then the node pools, the
cluster, Cloud SQL, the bucket and the network. With `high_performance` the
destroy waits 75 minutes between the cache and the bucket. Cloud SQL keeps
the instance name reserved for a week; the random suffix lets you apply again
at once.

## Tests

`terraform test` runs without a Google account (mocked providers).

`tests/smoke.sh` creates the whole stack in a project of yours, runs the
shared cluster checks (managers, API egress, load balancer, Flight SQL,
DuckDB over Quack with TLS, failover, Pod Security, allow-list) and the GKE
ones (Dataplane V2, Workload Identity, private nodes, local SSD on the query
nodes, the collector's IAM, metrics in Cloud Monitoring and logs in Cloud
Logging, a pool placed on the query nodes, warm reads with and without the
external file cache, DuckLake maintenance deletes on GCS, and with
`TIER=high_performance` Anywhere Cache hits), then destroys everything and
lists what is left. It bills while it runs: about 25 minutes with
`TIER=standard`, about 90 minutes with `TIER=high_performance` (75 of them
the destroy's wait for the disabled cache). Its header lists its inputs.

## Status

`terraform validate` and `terraform test` (mocked providers) pass.
`tests/smoke.sh` passed on 2026-12-02 in europe-west1-b with
`TIER=standard` (GKE 1.36.4-gke.2377000, REGULAR channel, Dataplane V2), in
about 25 minutes from apply to the end of teardown.

| Item | Result |
| --- | --- |
| Apply | about 10 minutes: cluster 3m45s, node pools 1m45s, Cloud SQL 4m47s (in parallel), QoD release 51s |
| Managers' Kubernetes API egress | private endpoint /32 and ClusterIP /32 on 443; the private endpoint was the `kubernetes` endpoint |
| Query nodes | `c3-standard-4-lssd`, ephemeral storage on local SSD (about 281 GiB allocatable) |
| Cloud Monitoring, Cloud Logging | QoD series and logs at the first poll; the collector's direct principal IAM was enough |
| Pool placement | a pool created with the `query_pool_placement` cohort ran on the query node and read from GCS |
| DuckLake maintenance deletes on GCS | `ducklake_cleanup_old_files` deleted 3 of 3 files through S3 batch delete (DuckDB 2.0.0 on the runner) |
| Warm reads | see Warm queries on GCS |
| Failover, allow-list, teardown | queries served with one manager left; a range without the runner refused TLS at once; nothing left after destroy |

`high_performance` was applied in three runs:

- Run 3 (2026-12-02) failed in `smoke_flightsql` on a manager readiness race (one
  manager routed to the new query pod, the next connection reached the other
  one), a defect of the shared smoke library, now fixed on main. Its Anywhere
  Cache was created in 15 minutes.
- Run 4 (2026-12-02) ran with that fix. Its cache was created in 6 minutes, and it passed
  every step up to the cache-state check: the GKE checks, managers, API
  egress, load balancer, Flight SQL, DuckDB over Quack with TLS, the
  collector's IAM, metrics and logs, the pool on the query nodes and the warm
  reads. It then failed on that check: gcloud prints the state in lower case
  (`running`) and the script compared it with `RUNNING` (fixed since). DuckLake
  maintenance, failover, Pod Security and the allow-list did not run with
  `high_performance`; they passed in the standard run.
- Run 5 (2026-12-03) ran with both fixes and passed every step, DuckLake
  maintenance, failover, Pod Security and the allow-list included. Its cache
  was created in 6m12s. The smoke test's own cache check read the state
  `RUNNING`, then found 34 `ReadObject` hits and 63 misses in Cloud
  Monitoring about 2 minutes after the reads.

Run 4's hits were read from Cloud Monitoring by hand: `storage.googleapis.com/anywhere_cache/request_count`
for run 4's bucket in europe-west1-b counted 150 `ReadObject` hits and 25
misses, consistent with XML API requests signed with the HMAC key: the
multipart methods (`CreateMultipartUpload`, `UploadPart`) appear in the same
series, and QoD has no other credential.

Proven: the cache serves QoD's XML API/HMAC reads (150 hits and 25 misses in
run 4; 34 hits and 63 misses in run 5's own check).
Speed-up not measured at this size (about 50 small files, where per-request
latency dominates); a larger dataset is needed to show one. Run 5's pool
`bi` (DuckDB's cache off, so every read goes through the Anywhere Cache) took
1499, 1208 and 1068 ms, against 1498, 1187 and 1089 ms in the standard run
without the cache.

The destroys measured the grace period that sets the 75-minute wait (see
"`high_performance`: Anywhere Cache"); with it, run 4's teardown took about
76 minutes and deleted the bucket at the first attempt, and so did run 5's.
Run 5 took about 91 minutes from start to the end of teardown.
