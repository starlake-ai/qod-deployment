# quack-on-demand on Google Cloud: single-node reference deployment

A Terraform stack that provisions a durable, secured quack-on-demand (QoD)
gateway on Google Cloud, with no Kubernetes, in a single `terraform apply`.
QoD runs as the pinned `starlakeai/quack-on-demand` Docker image under
systemd, on the host network. It is the GCP sibling of
[`../ovhcloud`](../ovhcloud/) and [`../aws/single-node`](../aws/single-node/):
same options, same hardening.

Three setup options shape the stack (defaults first):

| Variable | Values | What changes |
| --- | --- | --- |
| `ducklake_storage` | `s3`, `local` | DuckLake data in a GCS bucket reached through its S3-compatible API (`s3` means "the cloud's object storage"), or on a persistent disk mounted at `/srv/qod-data` |
| `postgres_mode` | `managed`, `local` | Catalog in Cloud SQL for PostgreSQL 16 (private IP only), or in a PostgreSQL container on the VM (127.0.0.1 only, data on the disk) |
| `network_mode` | `public`, `private` | Static external IP, or internal IP only with egress through Cloud NAT |

Layout: [`single-node/`](single-node/) is the stack (run Terraform there),
[`modules/`](modules/) holds its modules (network, postgres, storage,
instance, disk). For several VMs with at least two active-active managers
behind a load balancer, see [`fleet/`](fleet/). To run QoD as a Cloud Run
service instead of a VM (no SSH, one HTTPS URL for REST, FlightSQL and DuckDB
Quack), see [`cloud-run/`](cloud-run/).

## Architecture

Clients reach the manager VM on 31338 through the VPC firewall, from
`flightsql_allowed_cidrs` only. The operator uses SSH from `operator_cidr`
and tunnels 20900, unless `rest_ui_public` opens it. The catalog is in Cloud
SQL through Private Service Access, and the data in a GCS bucket reached
with an HMAC key. Labels that name a mode are options: `local` uses the VM's
disk, and `private` swaps the external IP for Cloud NAT.

```mermaid
flowchart LR
  client(["Clients<br/>flightsql_allowed_cidrs"])
  operator(["Operator<br/>operator_cidr"])
  subgraph proj["Google Cloud project"]
    eip["Static external IP<br/>(network_mode = public)"]
    subgraph vpc["VPC qod-vpc"]
      fw["Firewall rules<br/>tag qod-manager"]
      nat["Cloud NAT, internet egress<br/>(network_mode = private)"]
      subgraph subnet["Subnet 10.42.0.0/24, Private Google Access"]
        subgraph vm["Manager VM e2-standard-4, no service account"]
          mgr["quack-on-demand.service<br/>manager + local DuckDB nodes"]
          lpg[("Local PostgreSQL container<br/>127.0.0.1 (postgres_mode = local)")]
          ssd["Local NVMe SSD<br/>DuckDB spill (local_ssd_count)"]
          disk[("Persistent data disk<br/>/srv/qod-data (local modes)")]
          logs["journald<br/>container logs"]
        end
      end
    end
    psa["Private Service Access peering"]
    pg[("Cloud SQL PostgreSQL 16<br/>private IP, TLS required")]
    gcs[("GCS bucket<br/>DuckLake data, S3 XML API")]
    sa["Bucket service account<br/>roles/storage.objectAdmin"]
    hmac["HMAC key"]
  end
  client -->|"31338 Flight SQL (TLS)"| eip
  operator -->|"22 SSH, tunnel to 20900"| eip
  operator -->|"20900 REST/UI only if rest_ui_public"| eip
  eip --> fw
  fw --> mgr
  mgr -->|"5432 TLS (postgres_mode = managed)"| psa
  psa --> pg
  mgr -->|"5432"| lpg
  lpg --> disk
  mgr -->|"ducklake_storage = local"| disk
  mgr -->|"spill"| ssd
  mgr -->|"S3 XML API (ducklake_storage = s3)"| gcs
  mgr -->|"image pulls"| nat
  sa -.->|"objectAdmin"| gcs
  sa -.-> hmac
  hmac -.->|"in /etc/quack-on-demand.env"| mgr
  mgr -.->|"logs"| logs
```

The default setup (`s3`, `managed`, `public`):

```
                               Internet
                                  |
             allowed CIDRs --+-- operator_cidr (SSH; 20900 too with rest_ui_public)
                                 |               |
                                 v               v
+------------------------------------------------------------+
| Google Cloud project                                       |
|                                                            |
|  +------------------------------------------------------+  |
|  | manager VM (static external IP, no service account)  |  |
|  |                                                      |  |
|  | FlightSQL :31338 (TLS) -- allowed CIDRs only         |  |
|  | REST      :20900       -- closed, SSH tunnel         |  |
|  |                                                      |  |
|  | quack-on-demand.service (systemd, Docker image)      |  |
|  | scratch: local SSD or boot disk (DuckDB spill)       |  |
|  +------------------------------------------------------+  |
|                      |  VPC (Private Service Access)       |
|                      v                                     |
|      +----------------------------------------------+      |
|      | Cloud SQL for PostgreSQL 16 (catalog)        |      |
|      | private IP only, TLS required                |      |
|      +----------------------------------------------+      |
|                                                            |
|      +----------------------------------------------+      |
|      | GCS bucket (DuckLake data)                   |      |
|      | HMAC key of a bucket-scoped service account  |      |
|      +----------------------------------------------+      |
+------------------------------------------------------------+
```

With the default setup the VM holds no durable state: the catalog lives in
Cloud SQL and the data in the bucket. Either local mode moves that state onto
the persistent disk instead, which survives an instance replacement but is
destroyed by `terraform destroy`. Local SSDs, when present, are scratch only.

The VM carries no Google service account: QoD reaches the bucket with the
HMAC key of a dedicated service account that holds `roles/storage.objectAdmin`
on that one bucket. Cloud SQL is created with no public IP. The Cloud SQL
`qod` user is created through the API, which makes it a member of
`cloudsqlsuperuser` and gives it the CREATEDB QoD needs for its tenant
databases; the `postgres` maintenance database exists by default.

## Usage

Credentials come from the environment, never from tfvars: Application
Default Credentials (`gcloud auth application-default login`) or a key file
named by `GOOGLE_APPLICATION_CREDENTIALS`. The stack enables the APIs the
chosen modes need (Compute, plus Cloud SQL Admin and Service Networking for
`managed`, Storage and IAM for `s3`) and leaves them enabled on destroy.

```bash
cd single-node
cp terraform.tfvars.example terraform.tfvars   # project, operator_cidr, flightsql_allowed_cidrs, ssh_public_key, admin_password
terraform init
terraform apply
```

Cloud SQL is the long pole of the apply. Then:

```bash
IP=$(terraform output -raw manager_public_ip)    # network_mode = "private": manager_private_ip
ssh ubuntu@"$IP" 'sudo cloud-init status --wait && systemctl is-active quack-on-demand'
ssh -f -N -L 20900:localhost:20900 ubuntu@"$IP"  # REST/UI is never public by default
terraform output -raw flightsql_endpoint         # FlightSQL, TLS (self-signed unless tls_mode = "provided")
```

In `network_mode = "private"` the VM has no external IP. Set
`operator_cidr = "35.235.240.0/20"` (IAP TCP forwarding) and SSH with
`gcloud compute ssh ubuntu@$(terraform output -raw manager_instance) --tunnel-through-iap`,
or reach the internal IP from a VPN or a peered network.

FlightSQL is closed until `flightsql_allowed_cidrs` lists your ranges. With
`ducklake_storage = "local"` create DuckLake databases under
`/srv/qod-data/ducklake/<name>` (no bucket exists).

**First use.** QoD 0.14 has no static API key (a `QOD_API_KEY` is ignored):
sign in as `admin` with your `admin_password`, and give scripts a personal
access token (`qod auth pat create`). A fresh install has no tenant, and
FlightSQL refuses queries until a tenant, a database and a pool exist. Create
them with the `qod` CLI shipped in the manager container, on the VM:

```bash
sudo docker exec -it qod-manager qod login --url http://127.0.0.1:20900          # user admin
sudo docker exec -it qod-manager qod tenant create acme --display-name Acme
sudo docker exec -it qod-manager qod database create --tenant acme --name lake   # database acme_lake
sudo docker exec -it qod-manager qod pool create --tenant acme --db acme_lake --pool bi --size 1 --dual 1
```

Then connect a FlightSQL client with the `tenant` (`acme`) and `pool` (`bi`)
headers, or `qod login --url <REST URL>` and
`qod sql --tenant acme --pool bi --superuser "SELECT 42"` from your workstation
(`qod sql` takes the FlightSQL host from the login URL: tunnel 31338 too when
REST goes through a tunnel).

**Secrets** are never Terraform outputs. Read them on the host:
`ssh ubuntu@"$IP" sudo cat /etc/quack-on-demand.env`
(`QOD_ADMIN_PASSWORD`, `QOD_S3_*` for the HMAC key, `QOD_PG_PASSWORD`).
The same secrets travel in the instance's `user-data` metadata, which anyone
who can read the instance in this project (for example `roles/viewer`,
through the console or `gcloud compute instances describe`) can see. On the
VM itself only root can read it. Run the stack in a project whose readers you
trust with these secrets.

**Upgrade in place** (no rebuild): set `QOD_VERSION=<new>` in
`/etc/quack-on-demand.env` and `sudo systemctl restart quack-on-demand`; the
unit pulls the new image tag once. Set the same `qod_version` in
`terraform.tfvars` too: a later rebuild runs whatever tag Terraform renders
into cloud-init, and changing `qod_version` there replaces the VM.

**Logs:** `sudo journalctl CONTAINER_NAME=qod-manager -f` for QoD itself,
`sudo journalctl -u quack-on-demand` for the unit (preflight, database wait,
image pull). Local PostgreSQL runs as the `qod-postgres` unit
(`sudo journalctl CONTAINER_NAME=qod-postgres`).

**Rebuild:** `terraform apply -replace=module.instance.google_compute_instance.qod`.
Any change to the rendered cloud-init also replaces the VM: GCP applies a
metadata change in place, and cloud-init would not run again, so the stack
ties the instance to a hash of the script. The data disk (local modes) is
reattached as is; the static external IP survives. Nothing backs the data
disk up: snapshot it yourself if you run a local mode.

**Teardown:** the Cloud SQL instance has deletion protection on by default
(`db_deletion_protection = true`), so `terraform destroy` refuses it. Set it
to `false`, `terraform apply`, then `terraform destroy`. The bucket is not
`force_destroy`: empty it first (`gcloud storage rm -r gs://$(terraform output -raw ducklake_bucket)/**`)
or the destroy stops on it. The data disk is destroyed with no snapshot.

## Status

`terraform validate` and `terraform test` (10 runs against mock providers,
covering the setup options and the input guards) pass. A real-project
`terraform apply` has not been run yet. Unverified until one: DuckDB's
object deletes against GCS's S3-compatible XML API (what maintenance cleanup
relies on), the Docker daemon settings, and the data disk and local SSD
discovery. Treat this stack as ready for a first real apply, not as a
validated production deployment.
