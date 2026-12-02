# QoD on Azure Kubernetes Service (AKS)

One `terraform apply` creates an AKS cluster, an Azure Database for
PostgreSQL Flexible Server, a Blob Storage account and the identities, then
installs Quack on Demand with the shared
[`qod-kubernetes`](../../modules/qod-kubernetes/) module. Metrics go to an
Azure Monitor workspace (managed Prometheus) and logs to Application
Insights. Nothing holds a key: QoD and the collector sign in with Workload
Identity.

## Architecture

Clients reach the managers through the `qod-client` load balancer on 31338
and 9494, from `flightsql_allowed_cidrs` only. The operator uses the AKS API
and port-forwards 20900, unless `rest_ui_public` adds the `qod-admin-ui`
load balancer. Query pods run on the tainted query pool and reach Blob
Storage through Workload Identity. The collector, with its own identity,
sends metrics to Azure Monitor and logs to Application Insights.

```mermaid
flowchart LR
  client(["Clients"])
  op(["Operator"])
  subgraph rg["Resource group prefix-rg"]
    lb["Azure Standard LB<br/>Service qod-client"]
    lbui["Azure Standard LB<br/>Service qod-admin-ui, rest_ui_public"]
    api["AKS API server<br/>authorized IP ranges"]
    subgraph vnet["VNet 10.42.0.0/16"]
      subgraph nodesub["Node subnet 10.42.1.0/24, CNI Overlay, Cilium"]
        subgraph aks["AKS cluster"]
          subgraph sys["System pool, 2 x Standard_E2ds_v4"]
            mgr["QoD managers x2"]
          end
          subgraph qpool["Query pool, tainted, ephemeral OS disk"]
            qpod["Query pods<br/>spill on local disk"]
          end
          otel["qod-otel collector<br/>DaemonSet"]
        end
      end
      subgraph pgsub["PostgreSQL subnet 10.42.2.0/24, delegated"]
        pg[("Flexible Server PostgreSQL 16<br/>private access, TLS")]
      end
    end
    blob[("Storage account, container ducklake<br/>standard or high_performance, keys off")]
    idq["Managed identity prefix-qod<br/>Storage Blob Data Contributor"]
    ido["Managed identity prefix-otel<br/>Monitoring Metrics Publisher"]
    amw[("Azure Monitor workspace<br/>managed Prometheus")]
    appi[("Application Insights<br/>Log Analytics")]
  end

  client -->|"31338 Flight SQL, 9494 Quack TLS<br/>flightsql_allowed_cidrs"| lb
  op -->|"20900<br/>operator_cidr"| lbui
  op -->|"kubectl, port-forward 20900<br/>operator_cidr, api_server_extra_cidrs"| api
  lb --> mgr
  lbui --> mgr
  api --> mgr
  mgr -->|"creates"| qpod
  mgr -->|"5432"| pg
  qpod -->|"5432 catalog"| pg
  qpod -->|"az://ducklake/qod/"| blob
  qpod -.->|"Workload Identity"| idq
  idq -.-> blob
  mgr -.->|"metrics, logs"| otel
  qpod -.-> otel
  otel -.->|"Workload Identity"| ido
  otel -.->|"metrics, remote write"| amw
  otel -.->|"logs"| appi
```

```
  clients (flightsql_allowed_cidrs)              you (operator_cidr)
        | 31338 Flight SQL, 9494 quack:               | kubectl, terraform
        v                                             v
  Azure Standard LB (public IP)             AKS API server (authorized ranges)
+----------------------------------------------------------------------------+
| resource group <prefix>-rg, VNet 10.42.0.0/16                              |
|                                                                            |
|  node subnet 10.42.1.0/24 (Azure CNI Overlay, Cilium NetworkPolicy)        |
|   system pool  2 x Standard_E2ds_v4   2 managers (HA), add-ons             |
|   query pool   1 x Standard_E4ds_v4   query pods (tainted), ephemeral OS   |
|   every node   the qod-otel collector (DaemonSet)                          |
|                                                                            |
|  PostgreSQL subnet 10.42.2.0/24 (delegated)                                |
|   Flexible Server B_Standard_B2s, private access only                      |
|                                                                            |
|  Storage account, container ducklake (az://ducklake/qod/), keys off        |
|  Azure Monitor workspace, Log Analytics + Application Insights             |
+----------------------------------------------------------------------------+
```

## Prerequisites

- Terraform 1.12+, the Azure CLI, and `kubectl` to operate the cluster.
- `az login`, and the subscription in `ARM_SUBSCRIPTION_ID` (azurerm 4.x
  requires it):

  ```bash
  export ARM_SUBSCRIPTION_ID="$(az account show --query id -o tsv)"
  ```

- **Rights to create role assignments.** The stack grants roles to its
  identities (Network Contributor on the node subnet, Storage Blob Data
  Contributor on the container, Monitoring Metrics Publisher on the
  telemetry targets). Contributor alone is not enough: use Owner, or
  Contributor plus User Access Administrator (or Role Based Access Control
  Administrator) on the subscription.
- **Resource providers.** azurerm registers the common ones; register the
  Azure Monitor workspace's provider once per subscription:

  ```bash
  az provider register --namespace Microsoft.Monitor --wait
  ```

- **Quota.** The defaults need 8 vCPU of the Standard EDSv4 family, 10
  while the system pool upgrades, and about 12 while a pool is rotated (see
  Sizing). Check before applying:

  ```bash
  az vm list-usage --location francecentral \
    --query "[?name.value=='cores' || name.value=='standardEDSv4Family'].{name:name.localizedValue, used:currentValue, limit:limit}" -o table
  ```

  A new pay-as-you-go subscription often has 10 regional vCPU and 0 for
  some families (DSv5 among them). Pick sizes your quota allows (see Sizing),
  or request more in the portal (Quotas > Compute).
- **Your address in `operator_cidr`.** The API server only accepts
  `operator_cidr` and `api_server_extra_cidrs`, and Terraform's kubernetes and
  helm providers talk to it directly: run Terraform from one of those ranges
  (a CI runner needs its egress IP in `api_server_extra_cidrs`).

## Quick start

```bash
cd terraform/azure/kubernetes
cp terraform.tfvars.example terraform.tfvars   # set operator_cidr, location, flightsql_allowed_cidrs
terraform init
terraform apply
$(terraform output -raw kubeconfig_command)    # writes ./kubeconfig, never ~/.kube/config
export KUBECONFIG=$PWD/kubeconfig
kubectl -n qod get pods
```

Create about 20 minutes: the cluster and the Flexible Server in parallel,
then QoD.

Admin UI: `$(terraform output -raw admin_ui_command)`, then
http://127.0.0.1:20900/ui/ (user `admin`, password from
`terraform output -raw admin_password_command`). Clients connect to
`terraform output -raw lb_address` on 31338 (Flight SQL) and 9494 (DuckDB
`quack:`), with TLS; pin the certificate from `tls_cert_pem` (see the
module README, "TLS fingerprint").

## Sizing

| Pool | Default | Holds | Production |
| --- | --- | --- | --- |
| system | 2 x `Standard_E2ds_v4` (2 vCPU, 16 GiB) | AKS add-ons, 2 managers, the collector (one pod per node) | 2 or 3 x `Standard_E4ds_v5` or `_v6` |
| query | 1 x `Standard_E4ds_v4` (4 vCPU, 32 GiB), ephemeral OS disk | query pods, the collector (one pod per node) | `Standard_E8ds_v6` or `Standard_L8s_v3` and up |

- The defaults fit a 10 vCPU regional quota for creation and Kubernetes
  version upgrades: 2 x 2 + 4 = 8 vCPU, plus one surge node of 2 vCPU while
  the system pool upgrades. The query pool upgrades one node at a time, with
  no surge node.
- Changing a property that recreates a pool's nodes (its VM size, OS disk,
  `query_kubelet_disk_type`) rotates the pool through a temporary pool
  (`temporary_name_for_rotation`) of the same node count: about 12 vCPU with
  the defaults (8 plus 2 x 2 for the system pool, or 8 plus 4 for the query
  pool), over a 10 vCPU quota. Raise the quota first.
- **Query nodes and local disks.** The query pool uses an ephemeral OS disk,
  so kubelet, and with it the query pods' spill directory (an emptyDir), sits
  on the VM's local cache or temp disk instead of a remote managed disk. On
  v6 sizes with local NVMe (`Standard_E8ds_v6`, `Standard_D8ds_v6`) the
  ephemeral OS disk is on NVMe. `query_os_disk_size_gb` must fit the size's
  cache or temp disk. `query_kubelet_disk_type = "Temporary"` moves kubelet to
  the temp disk instead. L-series NVMe data disks are not used by QoD's
  emptyDir spill without custom node setup.
- `query_default_cpu` / `query_default_memory` (1 and 4Gi) are the requests
  of a query pod that declares none: three fit on the default query node.
  Set a pool's own `cpu` and `memory` when you create it.
- `aks_sku_tier = "Standard"` adds the API server uptime SLA. Use a General
  Purpose `db_sku` (`GP_Standard_D2ds_v5`) and `storage_replication_type =
  "ZRS"` for production.

## Running query pods on the query pool

The query pool is tainted: query pods land there only when their pool's
cohort placement says so. Without a placement they run on the system nodes.

```bash
terraform output -raw query_pool_placement      # the placement block
POD="$(kubectl -n qod get pod -l app.kubernetes.io/name=quack-on-demand -o jsonpath='{.items[0].metadata.name}')"
kubectl -n qod exec "$POD" -- qod manifest export > manifest.yaml
# under the pool, add:
#   cohorts:
#     - placement: <the block above>
#       distribution: { writeonly: 0, readonly: 0, dual: 1 }
kubectl -n qod exec -i "$POD" -- qod manifest import - < manifest.yaml
```

## Storage

- `object_storage_tier = "standard"`: a StorageV2 account.
  `"high_performance"`: a Premium block blob account (lower latency, lower
  transaction price, higher price per GB, no access tiers). Hierarchical
  namespace is off on both; QoD uses `az://ducklake/qod/` through the Blob API.
- The account has shared keys off. QoD's query pods get an Entra token
  through Workload Identity (the service account carries
  `azure.workload.identity/client-id`); QoD's identity holds Storage Blob
  Data Contributor on the container only.
- A new role assignment can take up to 30 minutes to apply. Until then the
  first statement that writes data may fail with
  `AuthorizationPermissionMismatch` (403); retry it.
- Terraform reaches the account with Entra ID too (`storage_use_azuread`).

## Catalog

Azure Database for PostgreSQL Flexible Server with private access: a
delegated subnet and a private DNS zone linked to the VNet, no public
endpoint. QoD connects as the server administrator, which has CREATEDB
without SUPERUSER. TLS stays required (`require_secure_transport`); QoD's
clients negotiate it but do not verify the server certificate. The pods'
PostgreSQL egress is narrowed to the delegated subnet.

`B_Standard_B2s` allows 429 connections, 414 of them for users (Azure reserves
15). `B_Standard_B1ms` (50 connections, 35 for users) is too few for the
managers plus one catalog connection per query pod.

## Monitoring

With `telemetry_destination = "azure_monitor"` (the default):

- **Metrics** go to the Azure Monitor workspace through Prometheus remote
  write. Query them with PromQL at `prometheus_query_endpoint` (grant
  yourself Monitoring Data Reader through `monitoring_reader_ids`), or add
  the workspace as a data source in Azure Managed Grafana and import QoD's
  dashboard (`terraform/modules/qod-kubernetes/dashboards/`).
- **Logs** go to Application Insights, stored in the Log Analytics
  workspace:

  ```bash
  az monitor log-analytics query --workspace "$(terraform output -raw log_analytics_workspace_id)" \
    --analytics-query "AppTraces | where TimeGenerated > ago(1h) | take 20" -o table
  ```

- The collector signs both with its own identity (Monitoring Metrics
  Publisher on the workspace's data collection rule and on Application
  Insights). Application Insights has local auth off: its connection string
  admits nothing by itself.

`in_cluster` installs Prometheus, Loki and Grafana in the cluster instead
(volumes on `managed-csi`); `otlp`, `remote_write` and `none` work as in the
module README.

## Costs

An estimate for the defaults in francecentral at pay-as-you-go list prices
(December 2026, USD, before taxes); check the
[pricing calculator](https://azure.microsoft.com/pricing/calculator/) for
your region:

| Item | Per month |
| --- | --- |
| 2 x `Standard_E2ds_v4` | about 245 |
| 1 x `Standard_E4ds_v4` | about 245 |
| Flexible Server `B_Standard_B2s`, 32 GiB | about 60 |
| Standard load balancer, public IPs | about 25 |
| Blob Storage, Azure Monitor, Log Analytics | usage based, a few dollars at test volumes |
| AKS control plane, `Free` tier | 0 (`Standard`: about 75) |

About USD 575 a month, or USD 0.80 an hour: destroy test stacks when done.

## Security

- Nothing is reachable from outside until `flightsql_allowed_cidrs` is set.
  The client load balancer's allow-list becomes an NSG rule, and the client
  IP is kept (`externalTrafficPolicy: Local`), so the NetworkPolicies filter
  on it too. 20900 stays behind `kubectl port-forward` unless
  `rest_ui_public`.
- The API server accepts `operator_cidr` and `api_server_extra_cidrs` only.
  The kubeconfig uses the cluster's local accounts (client certificates).
- No storage key, no telemetry key: Workload Identity for QoD and the
  collector, each with its own identity and narrowly scoped roles.
- PostgreSQL has no public endpoint.
- Terraform state holds the PostgreSQL password, the TLS key and the
  cluster's `kube_config` (a cluster-admin client certificate and key): keep
  it in an encrypted remote backend for team use. The `kubeconfig` file
  written by `kubeconfig_command` holds the same credentials; git ignores it.

## Destroy

```bash
terraform destroy
```

The module's LoadBalancer Services go first, while the nodes still run, so
the Azure load balancer rules and public IPs are released before the
cluster. The resource group goes last, with anything Azure added to it (the
Application Insights Smart Detection action group).

## Troubleshooting

- `Operation could not be completed as it results in exceeding approved ...
  Core quota`: see Quota under Prerequisites. Rotating a pool needs about 12
  vCPU with the defaults (Sizing).
- The first apply fails creating the cluster with a permission error on the
  node subnet: the control plane's Network Contributor role had not
  propagated yet. Run `terraform apply` again.
- Terraform hangs or times out on `kubernetes_*` or `helm_release`: your
  address is not in `operator_cidr` / `api_server_extra_cidrs`.
- `MissingSubscriptionRegistration` for `Microsoft.Monitor`: register it
  (Prerequisites).
- `AuthorizationFailed` on `roleAssignments/write`: the Terraform identity
  cannot create role assignments.
- 403 `AuthorizationPermissionMismatch` from QoD on Blob, or no metrics in
  the workspace, right after apply: role assignments take up to 30 minutes
  to apply.

## Tests

```bash
terraform init -backend=false
terraform test           # mocked providers: no Azure account, nothing created
```

`tests/smoke.sh` applies the stack in your subscription, runs the end-to-end
checks and destroys it (see the script's header).
