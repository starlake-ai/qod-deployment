# quack-on-demand on OVHcloud: single-node reference deployment

This is the sovereign-cloud reference deployment of quack-on-demand
(QoD): a Terraform stack that provisions a durable, secured
QoD gateway on OVHcloud Public Cloud, with no Kubernetes, in a single
`terraform apply`. QoD runs as the pinned `starlakeai/quack-on-demand`
Docker image under systemd, on the host network.

Three setup options shape the stack (defaults first):

| Variable | Values | What changes |
| --- | --- | --- |
| `ducklake_storage` | `s3`, `local` | DuckLake data in an OVH Object Storage bucket, or on a persistent Block Storage volume mounted at `/srv/qod-data` |
| `postgres_mode` | `managed`, `local` | Catalog in OVH managed PostgreSQL on the private network, or in a PostgreSQL container on the VM (127.0.0.1 only, data on the volume) |
| `network_mode` | `public`, `private` | Ext-Net public IP, or private network only with egress through an OVH Public Cloud Gateway |

The diagram below is the default (`s3`, `managed`, `public`).

The primary audience for this artifact is a cloud-provider partnership
conversation (OVHcloud today, a second sovereign cloud later): a working
reference architecture is the deliverable that makes such a partnership
concrete. End users who want to run QoD durably in their own OVHcloud
account are the secondary audience, and this same stack is what they use.

Layout: [`single-node/`](single-node/) is the single-VM stack described
here, [`fleet/`](fleet/) a multi-VM fleet (2+ managers, N workers, behind a
load balancer), and [`modules/`](modules/) the provider modules both use.

## Architecture

```
                               Internet
                                  |
             allowed CIDRs --+-- operator_cidr (SSH only)
                                 |               |
                                 v               v
+------------------------------------------------------------+
| OVHcloud Public Cloud                                      |
|                                                            |
|  +------------------------------------------------------+  |
|  | manager VM (Ext-Net)                                 |  |
|  |                                                      |  |
|  | FlightSQL :31338 (TLS) -- public, allowed CIDRs      |  |
|  | REST      :20900       -- closed, SSH tunnel         |  |
|  |                                                      |  |
|  | quack-on-demand.service (systemd, Docker image)      |  |
|  | scratch: local NVMe or root disk (DuckDB spill)      |  |
|  +------------------------------------------------------+  |
|                      |  private network                    |
|                      v                                     |
|      +----------------------------------------------+      |
|      | Managed PostgreSQL (catalog)                 |      |
|      | private network only, no public IP           |      |
|      +----------------------------------------------+      |
|                                                            |
|      +----------------------------------------------+      |
|      | S3 bucket (DuckLake data)                    |      |
|      | dedicated bucket-scoped credential           |      |
|      +----------------------------------------------+      |
+------------------------------------------------------------+
```

With the default setup the manager VM holds no durable state: DuckLake's
catalog lives in the managed PostgreSQL instance (reachable only over the
private network, never by public IP) and DuckLake's data lives in the S3
bucket. Either local mode moves that state onto the persistent Block Storage
volume instead, which survives an instance replacement but is destroyed by
`terraform destroy`. Local NVMe on the VM is scratch only, regenerable on any
rebuild.

## Usage

Credentials come from the environment, never from tfvars: the OVH API
(`OVH_ENDPOINT`, `OVH_APPLICATION_KEY`, `OVH_APPLICATION_SECRET`,
`OVH_CONSUMER_KEY`) and the OpenRC file of a Public Cloud OpenStack user
(`source openrc.sh`).

```bash
cd single-node
cp terraform.tfvars.example terraform.tfvars   # service_name, operator_cidr, flightsql_allowed_cidrs, ssh_public_key, admin_password
terraform init
terraform apply
```

Managed PostgreSQL is the long pole of the apply. Then:

```bash
IP=$(terraform output -raw manager_public_ip)    # network_mode = "private": manager_private_ip
ssh ubuntu@"$IP" 'sudo cloud-init status --wait && systemctl is-active quack-on-demand'
ssh -f -N -L 20900:localhost:20900 ubuntu@"$IP"  # REST/UI is never public by default
terraform output -raw flightsql_endpoint         # FlightSQL, TLS (self-signed unless tls_mode = "provided")
```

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
(`QOD_ADMIN_PASSWORD`, `QOD_S3_*`, `QOD_PG_PASSWORD`).

**Managed PostgreSQL user:** QoD connects as the cluster admin `avnadmin`,
the only user with CREATEDB (API-created users cannot be granted it), and
Terraform resets its password at create. On first start the VM creates the
`postgres` maintenance database QoD creates tenant databases from (OVH ships
only `defaultdb`).

**Upgrade in place** (no rebuild): set `QOD_VERSION=<new>` in
`/etc/quack-on-demand.env` and `sudo systemctl restart quack-on-demand`; the
unit pulls the new image tag once. Set the same `qod_version` in
`terraform.tfvars` too: a later rebuild runs whatever tag Terraform renders
into cloud-init, and changing `qod_version` there replaces the VM.

**Logs:** `sudo journalctl CONTAINER_NAME=qod-manager -f` for QoD itself,
`sudo journalctl -u quack-on-demand` for the unit (preflight, database wait,
image pull). Local PostgreSQL runs as the `qod-postgres` unit
(`sudo journalctl CONTAINER_NAME=qod-postgres`).

**Rebuild:** `terraform apply -replace=module.instance.openstack_compute_instance_v2.qod`.
The public IP changes; the data volume (local modes) is reattached as is.
Nothing backs the data volume up: snapshot it yourself if you run a local mode.

**Teardown:** the managed PostgreSQL cluster has deletion protection on by
default (`db_deletion_protection = true`), so `terraform destroy` refuses it.
Set it to `false`, `terraform apply`, then `terraform destroy`. The data
volume is destroyed with no snapshot.

## Status

`terraform validate` and `terraform test` (11 runs against mock providers,
covering the setup options and the input guards) pass. A real-account
`terraform apply` against OVHcloud has not been run yet: the volume device
discovery, the private-mode gateway and config drive, the Docker daemon
settings, the `avnadmin` password reset and the creation of the `postgres`
database are only proven by one. Treat this stack as ready for a first real
apply, not as a validated production deployment.
