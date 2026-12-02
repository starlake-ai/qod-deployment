# quack-on-demand on Cloud Run

A Terraform stack that runs quack-on-demand (QoD) as a Cloud Run service:
no VM, no SSH, one HTTPS URL with a Google-managed certificate that carries
all three client protocols. It is the serverless sibling of
[`../single-node`](../single-node/) in its default `s3` + `managed` setup.

## Architecture

Clients and operators use one HTTPS URL on 443, open as `ingress` sets, with
no IP allow-list. Cloud Run ends TLS and passes requests to the HAProxy
sidecar, which routes them to Flight SQL, Quack or the REST/UI. QoD reaches
Cloud SQL through Direct VPC egress and the GCS bucket with the HMAC key.
Secrets come from Secret Manager, and logs go to Cloud Logging.

```mermaid
flowchart LR
  client(["Clients and operators<br/>browser, qod CLI, ADBC/JDBC, DuckDB"])
  subgraph proj["Google Cloud project"]
    front["Cloud Run front end<br/>Google-managed TLS<br/>ingress = all, internal, ..."]
    subgraph run["Cloud Run service, one gen2 instance (min = max = 1)"]
      edge["edge: HAProxy :8080 h2c"]
      qod["qod: manager + local DuckDB nodes"]
      tmp["/duckdb-tmp<br/>ephemeral disk, spill only"]
    end
    runsa["Service account qod-run"]
    sm["Secret Manager<br/>5 secrets"]
    subgraph vpc["VPC qod-vpc"]
      subnet["Subnet 10.42.0.0/24<br/>Direct VPC egress, private ranges only"]
    end
    psa["Private Service Access peering"]
    pg[("Cloud SQL PostgreSQL 16<br/>private IP, TLS required")]
    gcs[("GCS bucket<br/>DuckLake data, S3 XML API")]
    sa["Bucket service account<br/>roles/storage.objectAdmin"]
    hmac["HMAC key"]
    logs["Cloud Logging<br/>one stream per container"]
  end
  client -->|"443 HTTPS, Flight SQL, Quack, REST/UI"| front
  front -->|"h2c 8080"| edge
  edge -->|"gRPC: 31338 Flight SQL"| qod
  edge -->|"/quack: 9494 Quack"| qod
  edge -->|"else: 20900 REST + UI"| qod
  qod -->|"spill"| tmp
  qod -->|"5432 TLS"| subnet
  subnet --> psa
  psa --> pg
  qod -->|"S3 XML API, internet egress"| gcs
  runsa -.->|"secretAccessor"| sm
  sm -.->|"secret env vars"| qod
  sm -.->|"haproxy.cfg"| edge
  sa -.->|"objectAdmin"| gcs
  sa -.-> hmac
  hmac -.->|"secret stored in"| sm
  qod -.->|"logs"| logs
  edge -.->|"logs"| logs
```

```
  clients: browser, qod CLI, ADBC/JDBC, BI tools, DuckDB
                    |
                    |  HTTPS :443, https://qod-<project number>.<region>.run.app
                    v
  Cloud Run front end: TLS, then h2c (HTTP/2 cleartext) to the instance
                    |
  +-----------------v---------------- one instance (min = max = 1), gen2 ---+
  |  container "edge": HAProxy :8080 (the only ingress port)                 |
  |     content-type application/grpc       -> 127.0.0.1:31338 FlightSQL, h2c |
  |     /quack, application/vnd.duckdb      -> 127.0.0.1:9494  Quack          |
  |     everything else                     -> 127.0.0.1:20900 REST + UI      |
  |  container "qod": the manager + its local DuckDB nodes                   |
  |     /duckdb-tmp: ephemeral disk (DuckDB spill only)                      |
  +-------------------|------------------------------|---------------------+
                      | Direct VPC egress            | internet egress
                      v private ranges only          v
     Cloud SQL for PostgreSQL 16, private IP     GCS bucket (S3 API, HMAC key)
     control plane qod + DuckLake catalogs       DuckLake parquet files
```

- **Why the sidecar.** A Cloud Run instance has one ingress port and QoD
  listens on three. All containers of an instance share `127.0.0.1`, so
  HAProxy splits the requests by content type and path. FlightSQL is gRPC and
  needs HTTP/2 end to end, hence the `h2c` port.
- **TLS** ends at Cloud Run. The manager runs with `PROXY_TLS_ENABLED=false`
  and `QOD_QUACK_TLS_ENABLED=false` and never sees a certificate. Clients
  verify a real Google-managed certificate, so no skip-verify.
- **One instance.** The manager owns its local nodes, and QoD without HA
  expects one manager per control plane. `min_instance_count = max = 1`, CPU
  always allocated (instance-based billing): the nodes, heartbeats and
  maintenance run between requests.
- **Nothing durable on the instance.** Cloud Run disks die with the
  instance, so the catalog is in Cloud SQL and the data in GCS. The
  ephemeral disk (`scratch_disk_gb`, default 10 GiB) only takes DuckDB spill.
  The container filesystem is in memory: what QoD writes outside
  `/duckdb-tmp` counts against `memory_gib`.
- **Secrets** (admin password, PostgreSQL password, HMAC secret, session
  key) live in Secret Manager and reach the container as secret env
  vars. The service runs as its own service account, which can read those
  secrets and nothing else. There are no secret outputs.

What gets created: the APIs, a VPC and subnet (Direct VPC egress), the
Private Service Access peering, Cloud SQL (`db-custom-1-3840`, private IP,
TLS required), the bucket with a scoped HMAC key (shared
[`../modules/postgres`](../modules/postgres/) and
[`../modules/storage`](../modules/storage/)), five Secret Manager secrets, a
service account, and the Cloud Run service (QoD container 4 vCPU / 16 GiB,
HAProxy sidecar 1 vCPU / 512 MiB).

## Exposure

`ingress = "all"` (default) puts the URL on the internet. Cloud Run has no
IP allow-list of its own, and the Cloud Run IAM check is off
(`invoker_iam_disabled`): it would demand a Google identity token in the same
`Authorization` header the FlightSQL and Quack clients use. QoD's own login is
the gate, so set a long `admin_password` and hand out personal access tokens
rather than the admin password.

- `ingress = "internal"`: only this project's VPC networks (a VPN, a peered
  network, a VM) reach the URL.
- `ingress = "internal-and-cloud-load-balancing"`: internal plus an external
  Application Load Balancer you add in front, for Cloud Armor IP allow-lists.
  The stack does not create that load balancer.

## Usage

Prerequisites: Terraform >= 1.7, the `gcloud` CLI, Application Default
Credentials (`gcloud auth application-default login`), and a project where
you can enable APIs, create Cloud SQL, Secret Manager secrets and Cloud Run
services. Above 10 GiB of `scratch_disk_gb`, request a Cloud Run ephemeral
disk quota increase first.

```bash
cd terraform/gcp/cloud-run
cp terraform.tfvars.example terraform.tfvars   # project, region, admin_password
terraform init
terraform apply                                # Cloud SQL is the long pole, about 10 minutes
terraform output url
curl -s "$(terraform output -raw url)/health"  # {"status":"ok",...}
```

**First use.** QoD 0.14 has no static API key: sign in as `admin` with
`admin_password`. A fresh install has no tenant, and FlightSQL refuses
queries until a tenant, a database and a pool exist. There is no SSH: drive
the REST API from your workstation.

```bash
eval "$(terraform output -raw qod_cli_env)"    # QOD_MANAGER_URL, QOD_HOST, QOD_PORT=443, QOD_TLS=true
qod login --url "$QOD_MANAGER_URL" --username admin
qod tenant create acme --display-name Acme
qod database create --tenant acme --name lake  # database acme_lake, data under gs://<bucket>/acme_lake/
qod pool create --tenant acme --db acme_lake --pool bi --size 1 --dual 1
qod sql --tenant acme --pool bi --superuser "SELECT 42"
```

`QOD_HOST`, `QOD_PORT` and `QOD_TLS` are needed because the manager reports
its own edge (port 31338, no TLS), not the Cloud Run front. The same goes for
other clients:

- FlightSQL (ADBC, JDBC, DBeaver, BI tools): `terraform output -raw flightsql_uri`
  (`grpc+tls://<host>:443`) with the `tenant` and `pool` headers.
- DuckDB: `terraform output -raw duckdb_attach`. The Quack token is
  `tenant=..&pool=..&user=..&password=..` (`&superuser=true` for `admin`);
  personal access tokens are not accepted on that wire.
- Admin UI: `<url>/ui/`.

**Logs:** `terraform output -raw logs_command` (the manager), or the Cloud
Run console, one stream per container (`qod`, `edge`).

**Upgrade:** set `qod_version` and `terraform apply`: Cloud Run rolls out a
new revision.

**Rollouts.** A new revision starts, passes its startup probe, takes the
traffic, then the old one stops. For a minute or so two managers run against
the same control plane, which QoD without HA does not coordinate, and open
sessions on the old revision are cut. Deploy changes in a quiet window.

**Teardown:** Cloud SQL has deletion protection on by default: set
`db_deletion_protection = false` and apply first. The bucket is not
force-destroyed: empty it (`gcloud storage rm -r gs://<bucket>/**`), then
`terraform destroy`. The destroy removes everything that bills, then usually stops at
the subnet ("already being used by ... serverless-ipv4-cloudrun-..."):
Cloud Run releases its Direct VPC egress addresses some time after the
service is deleted. The VPC and subnet cost nothing; run `terraform destroy`
again later to remove them.

## Status

What has been checked, as of 2026-11-25:

| Item | Result |
| --- | --- |
| `terraform validate`, `terraform test` (mock providers, 12 runs) | pass |
| Request routing with the real images (QoD 0.14.2, HAProxy 3.0.31) in Docker, behind a stand-in for Cloud Run's front end that sends every request as h2c | REST and UI, FlightSQL and DuckDB Quack all answered through the one port |
| Real `terraform apply` in europe-west1 (defaults: 4 vCPU / 16 GiB, 10 GiB scratch, `db-custom-1-3840`) | 39 resources created; the revision passed its startup probe |
| REST and UI over the service URL | `/health` and `/ui/` answer 200; `qod login`, `tenant create`, `database create`, `pool create` from a workstation |
| Local nodes in the gen2 sandbox | the pool's dual node started on 127.0.0.1:21900 and reported healthy |
| FlightSQL, `grpc+tls://<host>:443` | `qod sql` wrote a 1,000,000-row table and read it back (sum 499999500000) |
| DuckLake data in GCS | the table's file is at `gs://<bucket>/acme_lake/main/t/`: a database's data sits at the bucket root, next to `qod/`, not under it |
| Spill on the ephemeral disk | a sort of 30M strings (about 1.5 GB) finished under `memory_limit = 600MB`; DuckDB's `temp_directory` was a node folder under `/duckdb-tmp`, so the disk is writable by the image's non-root user |
| DuckDB Quack, `ATTACH 'quack:<host>:443'` | DuckDB 2.0 attached with a password token and read the same table |

Not checked yet: a revision rollout with traffic in flight (two managers
overlapping, see Rollouts), behaviour after Cloud Run restarts the instance,
and `ingress = "internal"`.
