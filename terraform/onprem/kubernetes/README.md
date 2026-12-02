# QoD on your own Kubernetes or k3s

Installs Quack on Demand into a cluster you already run, through your
kubeconfig. PostgreSQL (CloudNativePG) and an S3 store (SeaweedFS) are
installed in the cluster unless you point at your own, and an OpenTelemetry
Collector ships metrics and logs to Prometheus, Loki and Grafana in the
cluster, or to your backend.

## Architecture

Clients reach the managers on 31338 and 9494 through your load balancer,
which keeps the client IP so the NetworkPolicy can check it against
`flightsql_allowed_cidrs`. The operator uses `kubectl port-forward` for the
REST API, the admin UI and Grafana. By default PostgreSQL and the S3 store
run in `qod-data`; the arrows labeled "or" lead to the external
alternatives.

```mermaid
flowchart LR
  client(["Clients<br/>flightsql_allowed_cidrs"])
  operator(["Operator<br/>kubectl"])
  subgraph cluster["Your Kubernetes or k3s cluster"]
    lb["Load balancer<br/>ServiceLB, MetalLB, kube-vip<br/>or NodePort"]
    kapi["Kubernetes API"]
    subgraph nsqod["Namespace qod"]
      mgr["Managers<br/>2 by default, HA"]
      qp["Query pods"]
    end
    subgraph nsdata["Namespace qod-data, bundled mode"]
      pg[("CloudNativePG<br/>PostgreSQL 16")]
      s3[("SeaweedFS S3 :8333<br/>high_performance: volumes<br/>on fast_storage_class")]
    end
    cnpg["CloudNativePG operator<br/>cnpg-system"]
    subgraph nstel["Namespace qod-telemetry"]
      otel["OTel Collector<br/>DaemonSet"]
      prom["Prometheus"]
      loki["Loki"]
      graf["Grafana"]
    end
  end
  extpg[("External PostgreSQL<br/>postgres_mode = external")]
  exts3[("External S3<br/>object_store_mode = external")]
  backend["OTLP or remote write backend"]

  client -->|"31338 Flight SQL<br/>9494 Quack TLS"| lb
  lb -->|"source ranges + NetworkPolicy"| mgr
  operator -->|"port-forward 20900<br/>REST and admin UI"| mgr
  operator -->|"port-forward 3000"| graf
  mgr -->|"create query pods"| kapi
  mgr -->|"8080"| qp
  mgr -->|"5432"| pg
  qp -->|"5432"| pg
  qp -->|"8333, static S3 keys"| s3
  cnpg -->|"manages"| pg
  mgr -.->|"or"| extpg
  qp -.->|"or"| exts3
  otel -.->|"scrape 20900"| mgr
  otel -.-> prom
  otel -.-> loki
  graf -.-> prom
  graf -.-> loki
  otel -.->|"otlp or remote_write"| backend
```

```
   clients (flightsql_allowed_cidrs)          you (kubectl)
          | 31338 Flight SQL, 9494 quack:          | port-forward 20900, 3000
   +------v---------------------------------------v-----------------+
   | namespace qod        2 managers (HA)  ->  query pods            |
   | namespace qod-data   CloudNativePG, SeaweedFS (S3)              |
   | namespace qod-telemetry   collector -> Prometheus, Loki, Grafana|
   +-----------------------------------------------------------------+
```

## Prerequisites

- A Kubernetes 1.28+ or k3s cluster and a kubeconfig for it, with rights to
  create namespaces, cluster roles (CloudNativePG, the collector) and CRDs.
- A CNI that enforces NetworkPolicy (k3s does out of the box; on `generic`
  check yours: Calico, Cilium and kube-router do, plain Flannel does not).
- `distribution = "generic"`: a storage class (`storage_class`).
- On Cilium where the API server runs on the cluster's own nodes or on host
  network (kubeadm, k3s with Cilium), the managers' egress to the Kubernetes
  API is an ipBlock rule that Cilium does not match against node or
  host-network IPs, so the managers cannot create query pods. Set
  `policy-cidr-match-mode: nodes` (Cilium 1.15+), or add a CiliumNetworkPolicy
  allowing the managers `toEntities: [kube-apiserver]`. Managed control planes
  are not affected: on AKS and GKE (Cilium 1.19) the rule matched the API
  server.
- A load balancer implementation (k3s ServiceLB, MetalLB, kube-vip, a
  cloud's), or `lb_service_type = "NodePort"`. The client NetworkPolicy
  filters by source IP, so the load balancer must keep the client IP (the
  Services set `externalTrafficPolicy: Local`). One that source-NATs every
  client needs `lb_snat_cidrs` (see Security).
- No CloudNativePG operator already running: the stack installs its own in
  `cnpg-system`, and two operators would fight over the same CRDs. If your
  cluster has one, use `postgres_mode = "external"` (point it at a cluster
  that operator manages, or any PostgreSQL), or remove the existing operator
  first.
- Terraform 1.12+.

## Managed Kubernetes (validated)

`tests/smoke-cluster.sh` passed on each of these on 2026-12-02, on a fresh
cluster with `distribution = "generic"` and the settings below in
`TFVARS_EXTRA`. AKS and GKE passed as is; EKS and OVH MKS passed with the
fixes now on this branch (`lb_annotations`, the API Service address in the
managers' egress, `lb_snat_cidrs`), proven on patched copies. The whole stack fits on 3 nodes of 2 vCPU and 16 GB (AKS:
about 3.1 vCPU requested).

| Cloud | Kubernetes | Policy engine | `storage_class` | Load balancer |
| --- | --- | --- | --- | --- |
| AKS | 1.36 | Azure CNI powered by Cilium 1.19 | `managed-csi` | IP, keeps the client IP |
| EKS | 1.35 | Amazon VPC CNI 1.23, network policy agent 1.5 | `gp3` (create it) | NLB hostname, keeps the client IP |
| GKE | 1.36 | Dataplane V2 (Cilium 1.19) | `standard-rwo` | IP, keeps the client IP |
| OVH MKS | 1.36 | Canal (Calico 3.33, Flannel 0.24) | `csi-cinder-high-speed` | IP, source-NATs (`lb_snat_cidrs`) |

**AKS**

- A policy engine: Azure CNI powered by Cilium (`--network-plugin azure
  --network-plugin-mode overlay --network-dataplane cilium`, validated), or
  `--network-policy azure` or `calico`.
- `storage_class = "managed-csi"`. For `fast_storage_class`,
  `managed-csi-premium` (Premium SSD, not NVMe).
- The load balancer needs no annotation; `loadBalancerSourceRanges` becomes
  an NSG rule.
- If the API server uses authorized IP ranges, include the machine that runs
  Terraform. The pods reach the API through the cluster's outbound IP, which
  AKS allows by itself.

**EKS**

- The vpc-cni addon with `{"enableNetworkPolicy": "true"}` in its
  configuration; without it nothing enforces NetworkPolicy.
- The aws-ebs-csi-driver addon with its IAM role (Pod Identity or IRSA), and a
  gp3 StorageClass (`ebs.csi.aws.com`): EKS has no default class. Then
  `storage_class = "gp3"`.
- `lb_annotations = { "service.beta.kubernetes.io/aws-load-balancer-type" =
  "nlb" }`. The default Classic LB hides the client IP even with
  `externalTrafficPolicy: Local`, and the client NetworkPolicy would drop
  every client. The in-tree NLB keeps it and honours
  `loadBalancerSourceRanges`; the AWS Load Balancer Controller is not needed.
- `lb_address` is a hostname; first connections can take 1 to 2 minutes.
- The VPC CNI agent filters before kube-proxy's DNAT, so the managers' API
  egress also admits the `kubernetes` Service ClusterIP (the stack does it).

**GKE**

- Dataplane V2 (`--enable-dataplane-v2`, validated), or
  `--enable-network-policy`. Without either, GKE does not enforce
  NetworkPolicy.
- `storage_class = "standard-rwo"`. For `fast_storage_class`, `premium-rwo`.
- The load balancer needs no annotation; `loadBalancerSourceRanges` becomes
  GCE firewall rules.

**OVH MKS**

- Canal enforces NetworkPolicy out of the box.
- `storage_class = "csi-cinder-high-speed"` was validated. The cluster's
  default, `csi-cinder-high-speed-gen2`, should work too.
- Size the project's quota first: the default RAM quota of a region (44 GB
  in GRA9) does not fit 3 x b3-16. The run used 2 x b3-16 and 1 x c3-8.
- Octavia source-NATs every client through the cluster's gateway,
  `k8s-cluster-<cluster id>`, so set `lb_snat_cidrs` to that gateway's
  external IP, for example `["203.0.113.9/32"]`. Read it from
  `GET /cloud/project/{serviceName}/region/{region}/gateway`: the entry named
  `k8s-cluster-<cluster id>`, field `externalInformation.ips`. The Control
  Panel (Public Cloud, Gateway) shows it too, and so does an echo pod behind a
  LoadBalancer Service. `loadBalancerSourceRanges` becomes the Octavia
  listener's allow-list and filters the clients.
- The `loadbalancer.openstack.org/proxy-protocol` annotation carries the
  client IP, but QoD does not parse PROXY headers: do not set it.
- A load balancer can get stuck in PROVISIONING or ERROR (an OVH-side
  conflict with the gateway creation was seen), and its Service then never
  goes: the cloud controller's finalizer cannot delete such a load balancer.
  Delete the load balancer and its floating IP through the OVH API or the
  Control Panel; the finalizer then clears by itself, and `terraform destroy`
  can finish. Do not remove the finalizer by hand.
- Deleting the MKS cluster leaves the gateway `k8s-cluster-<cluster id>`,
  which keeps a public IP, and the private network of the same name (both
  still active 11 minutes after the cluster was gone). Delete them after the
  cluster: the gateway
  (`DELETE /cloud/project/{serviceName}/region/{region}/gateway/{id}`), then
  the network (`DELETE /cloud/project/{serviceName}/region/{region}/network/{id}`),
  or in the Control Panel.

## Deploy

```bash
cd terraform/onprem/kubernetes
cp terraform.tfvars.example terraform.tfvars   # distribution, flightsql_allowed_cidrs
terraform init
terraform apply
terraform output
```

| Variable | Default | What it does |
| --- | --- | --- |
| `distribution` | required | `k3s` or `generic`: storage class, PostgreSQL instances (1 or 2), SeaweedFS servers (1 or 3) |
| `flightsql_allowed_cidrs` | `[]` | Who reaches 31338 and 9494. Empty: no Service, nobody |
| `postgres_mode` | `bundled` | `external` + `external_postgres` to use your PostgreSQL |
| `postgres_pod_cidrs` | k3s pod network on k3s, none on generic | Extra ranges bundled PostgreSQL accepts (see Security) |
| `object_store_mode` | `bundled` | `external` + `external_s3` for Ceph RGW, MinIO, an appliance |
| `object_storage_tier` | `standard` | `high_performance`: SeaweedFS volumes on `fast_storage_class` (NVMe) |
| `storage_class` | local-path on k3s | Storage class of every volume; required on `generic` |
| `telemetry_destination` | `in_cluster` | `otlp`, `remote_write` or `none` |
| `manager_replicas` | `2` | Managers in HA mode |
| `tls_mode` | `self-signed` | `provided` with `tls_cert_pem` / `tls_key_pem` |
| `lb_service_type` | `LoadBalancer` | `NodePort` without a load balancer; see `node_ports`. A node port answers only on the nodes running a manager |
| `rest_ui_public` | `false` | Opens 20900 to `operator_cidr` only |
| `lb_annotations` | `{}` | Annotations of the client and admin Services, for the cloud load balancer (EKS: the NLB) |
| `lb_snat_cidrs` | `[]` | Addresses a source-NATing load balancer delivers clients from (OVH MKS: the gateway IP); see Security |

Outputs: `lb_address` (null until `flightsql_allowed_cidrs` is set),
`node_ports`, `admin_ui_command`, `admin_password_command`, `tls_cert_pem`,
`grafana_command`, `grafana_password_command`, `query_pool_placement`,
`postgres_host`, `s3_endpoint`. Secrets are never outputs: the commands read
them from the cluster.

## First use

The manager image has no ADBC driver, so `qod sql` does not run in the pod.
Administration runs in a manager pod. SQL runs from your machine, through the
load balancer.

```bash
ADMIN_PASSWORD=$(eval "$(terraform output -raw admin_password_command)")

POD=$(kubectl -n qod get pod -l app.kubernetes.io/name=quack-on-demand -o jsonpath='{.items[0].metadata.name}')
# One pod for every call: qod login keeps its session in that pod.
echo "$ADMIN_PASSWORD" | kubectl -n qod exec -i "$POD" -- qod login --url http://127.0.0.1:20900 --password-stdin
kubectl -n qod exec -i "$POD" -- qod tenant create acme --display-name Acme
kubectl -n qod exec -i "$POD" -- qod database create --tenant acme --name lake
kubectl -n qod exec -i "$POD" -- qod pool create --tenant acme --db acme_lake --pool bi --size 1 --dual 1
```

The first query pod pulls its image: the pool answers after a minute or two.

The admin UI: `$(terraform output -raw admin_ui_command)`, then
http://127.0.0.1:20900/ui/.

**Flight SQL** from your machine, with the `qod` CLI installed. Log in through
the port-forward, then `qod sql` reaches the load balancer (your address must
be in `flightsql_allowed_cidrs`):

```bash
eval "$(terraform output -raw admin_ui_command)" &       # port-forward 20900
sleep 3                                                  # let the forward bind
qod login --url http://127.0.0.1:20900 --password-stdin <<< "$ADMIN_PASSWORD"
echo "$ADMIN_PASSWORD" | qod sql --tenant acme --pool bi --superuser "SELECT 42"
kill %1                                                  # stop the port-forward
```

With `lb_service_type = "NodePort"`, connect to a node running a manager on
the port from `node_ports`: the Services use `externalTrafficPolicy: Local`
so the NetworkPolicy sees your real IP, and the other nodes do not answer.
List those nodes with
`kubectl -n qod get pod -l app.kubernetes.io/name=quack-on-demand -o wide`.

`qod sql` reads the password from stdin when it is not a terminal.

**DuckDB** pins the self-signed certificate:

```bash
terraform output -raw tls_cert_pem | openssl x509 -noout -fingerprint -sha256 | cut -d= -f2
```

```sql
ATTACH 'quack:<lb_address>:9494' AS qod (TYPE quack,
  TOKEN 'tenant=acme&pool=bi&user=admin&password=<password>&superuser=true',
  SSL_FINGERPRINT '<fingerprint>');
```

In-cluster clients reach the managers when their pods carry the label
`qod.starlake.ai/client=true`. The chart admits that label on every manager
port, so such pods reach the REST API and admin UI (20900) as well as Flight
SQL (31338) and Quack (9494); give it to trusted pods only. The telemetry
collector is admitted on the same ports (it scrapes 20900).

## Query nodes

Query pods spill to their container's writable layer: give them nodes whose
container runtime sits on fast local disks. Label (and taint) those nodes,
set `query_node_selector` and `query_tolerations`, then pin each pool to them
through its cohort placement:

```bash
terraform output -raw query_pool_placement      # the placement block
kubectl -n qod exec "$POD" -- qod manifest export > manifest.yaml
# under the pool, add:
#   cohorts:
#     - placement: <the block above>
#       distribution: { writeonly: 0, readonly: 0, dual: 1 }
kubectl -n qod exec -i "$POD" -- qod manifest import - < manifest.yaml
```

## Monitoring

With `in_cluster`: `$(terraform output -raw grafana_command)`, open
http://127.0.0.1:3000 (user `admin`, password from
`grafana_password_command`). The QoD dashboard is in the QoD folder; logs are
in Explore, data source Loki, label `k8s_namespace_name="qod"`.

With `otlp` or `remote_write`, metrics and logs go to your backend (Grafana
Cloud, Datadog, Elastic...); credentials live in a Secret of the telemetry
namespace.

## Security

- Nothing is reachable from outside until `flightsql_allowed_cidrs` is set
  (or `rest_ui_public` opens the admin UI to `operator_cidr`). Data clients
  never reach 20900.
- Flight SQL and Quack use TLS. One certificate serves every manager.
- NetworkPolicies: managers accept the data ports from the allowed ranges and
  labelled in-cluster clients. Bundled PostgreSQL accepts the QoD namespace;
  bundled SeaweedFS accepts QoD's pods only. In `qod-telemetry`, Prometheus
  and Loki accept the collector and Grafana only; nothing else there accepts
  any connection (port-forwards still work).
- `lb_snat_cidrs`: behind a load balancer that source-NATs (OVH MKS), every
  client arrives from the same address, so the client policy, and the admin
  one with `rest_ui_public`, admit those addresses on their ports. The pods
  can then no longer tell clients apart: the load balancer's allow-list
  (`loadBalancerSourceRanges`, still `flightsql_allowed_cidrs` and
  `operator_cidr`) is the only client filter. Nor can they tell load
  balancers apart: every load balancer of the cluster delivers from that
  address, so any LoadBalancer Service that forwards to the managers is
  admitted on those ports, whatever its own allow-list.
- Query pods run user SQL and never reach the instance metadata service
  (169.254.169.254): an external S3 store on a port other than 443 is opened
  to every IPv4 address except that one.
- On k3s, bundled PostgreSQL also accepts the whole pod network
  (`postgres_pod_cidrs`, default 10.42.0.0/16). Every pod in every namespace
  of the cluster can then open a connection to 5432; logging in still needs
  the generated password. The reason: a QoD query pod opens its catalog
  connection once, as soon as it starts, and never retries, while k3s admits a
  new pod by namespace only about a second later. `postgres_pod_cidrs = []`
  opts out, and new query pods may then start without their catalog. Set the
  variable if your k3s uses another `--cluster-cidr`. On `generic` the default
  is none.
- Every password and key is generated by Terraform and stored as a Secret.
  Terraform state therefore holds secrets: keep it local and out of Git, or
  in an encrypted remote backend.
- Rotation: a new TLS certificate rolls the managers by itself (its checksum
  is a pod annotation). The PostgreSQL and S3 passwords are read at start
  only, and no hash of them goes into Helm values: after changing one
  (`external_postgres_password`, the external S3 keys, or a regenerated
  bundled password), restart the managers once `terraform apply` is done:

  ```bash
  kubectl -n qod rollout restart deploy/qod-quack-on-demand
  kubectl -n qod rollout status deploy/qod-quack-on-demand
  ```

  Query pods spawned before the restart keep the old credentials until they
  are recycled: recycle the pools (scale them to 0 and back).

## Notes

- The managers reach the Kubernetes API at the `kubernetes` endpoint
  addresses read at apply time, and at its Service ClusterIP. The ClusterIP is
  stable; the endpoints can move (EKS moved them within about 2 hours). Most
  policy engines need the endpoints, so if they change, run `terraform apply`
  again. With no endpoints to read, the managers may reach every address on
  443 and 6443.
- The QoD chart has no PostgreSQL `sslmode` setting: the managers connect
  with the JDBC default. CloudNativePG serves TLS when asked.
- Bundled PostgreSQL has no backups yet. Next step: CloudNativePG backups to
  the SeaweedFS bucket.
- Pod Security: the `qod` namespace enforces `baseline`, not `restricted`
  (it warns on `restricted`). The chart 0.16.1 manager pods set no
  `seccompProfile`, which `restricted` requires.
- Quack DETACH: with QoD 0.16.1, each DuckDB Quack DETACH (also run when
  DuckDB exits) waits about 60 s. A short DuckDB script takes over a minute to
  exit.
- nodePortRange: the module pins the chart's `networkPolicy.nodePortRange` to
  8080, the port query pods listen on. The chart 0.16.1 default range
  21900-22500 does not match it.
- CloudNativePG readiness: at the first apply the managers may restart once or
  twice while PostgreSQL becomes ready. That is expected. The smoke run saw
  two restarts and the managers ready about 1 minute after start.

## Teardown

```bash
terraform destroy
```

This deletes the namespaces, so the data in the bundled PostgreSQL and
SeaweedFS goes with them.

The CloudNativePG operator lives in its own namespace, `cnpg-system`. Its
Helm release is removed, but Helm keeps the CRDs, so they stay in the cluster.
To remove them too, once no other CloudNativePG cluster uses them:

```bash
kubectl delete namespace cnpg-system
kubectl get crd -o name | grep cnpg.io | xargs kubectl delete
```

## Tests

`terraform test` runs without a cluster.

`tests/smoke-k3d.sh` runs the whole stack on a throwaway k3d cluster: TLS
clients through the load balancer, metrics and logs, the telemetry
NetworkPolicies, manager failover, the allow-list and a clean destroy (every
namespace gone). It takes about 15 to 20 minutes. It needs docker, k3d, kubectl,
terraform, duckdb and the `qod` CLI on your machine (also openssl, curl and
perl). It works on a copy of the Terraform tree in a temporary directory and
never touches the checkout's state or your own kubeconfig; it installs the
providers pinned by the stack's `.terraform.lock.hcl`.

`tests/smoke-cluster.sh` runs the same checks on an existing cluster (AKS, EKS,
GKE, OVH MKS, your own k3s), destroys the stack afterwards and leaves the
cluster in place; `smoke-k3d.sh` is a wrapper around it. Give it a dedicated
`KUBECONFIG`, your address as the load balancer sees it in `CLIENT_CIDR` (for
example `203.0.113.7/32`) and the cloud's settings in a `TFVARS_EXTRA` file;
its header lists every input. The checks themselves live in
`terraform/modules/qod-kubernetes/tests/smoke-lib.sh`, which every
Kubernetes stack's smoke test shares.
