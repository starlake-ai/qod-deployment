# quack-on-demand on Microsoft Azure: single-node deployment

A Terraform stack that provisions a QoD gateway on one Azure VM in a single
`terraform apply`. QoD runs as the pinned `starlakeai/quack-on-demand` Docker
image under systemd, on the host network. It is the Azure twin of
[`../ovhcloud`](../ovhcloud/) and [`../aws/single-node`](../aws/single-node/):
same setup options, same hardening, same operating commands.

Three setup options shape the stack (defaults first):

| Variable | Values | What changes |
| --- | --- | --- |
| `ducklake_storage` | `s3`, `local` | DuckLake data in Azure Blob Storage (the value keeps the name shared with the other clouds: "the cloud's object storage"), or on a persistent managed disk mounted at `/srv/qod-data` |
| `postgres_mode` | `managed`, `local` | Catalog in Azure Database for PostgreSQL Flexible Server with private access, or in a PostgreSQL container on the VM (127.0.0.1 only, data on the disk) |
| `network_mode` | `public`, `private` | Static public IP on the VM, or no public IP with egress through a NAT gateway |

Layout: [`single-node/`](single-node/) is the stack (run Terraform there),
[`modules/`](modules/) holds its modules (network, postgres, storage,
instance). For several VMs with 2 or more active-active managers behind a
load balancer, see the fleet stack in [`fleet/`](fleet/).

To run QoD on AKS (managed Kubernetes, Workload Identity, Azure Monitor),
see [`kubernetes/`](kubernetes/).

## Architecture

Clients reach the manager VM on 31338, and the operator on 22, through the
subnet NSG (`flightsql_allowed_cidrs`, `operator_cidr`). The REST/UI on
20900 goes through an SSH tunnel, unless `rest_ui_public` opens it. The
catalog is Flexible Server or a local container, and the data is the Blob
container or the data disk. In private mode the VM has no public IP and
leaves through the NAT gateway.

```mermaid
flowchart LR
  client(["Clients"])
  op(["Operator"])
  subgraph rg["Resource group prefix-rg"]
    pip["Static public IP<br/>network_mode = public"]
    nat["NAT gateway<br/>network_mode = private"]
    subgraph vnet["VNet 10.42.0.0/16"]
      subgraph vmsub["VM subnet 10.42.1.0/24, NSG"]
        subgraph vm["Manager VM, vm_size"]
          mgr["quack-on-demand.service<br/>manager container"]
          qn["Query node (DuckDB)<br/>spawned by the manager"]
          scratch["Scratch: local NVMe,<br/>temp disk or OS disk"]
          lpg[("Local PostgreSQL container<br/>postgres_mode = local")]
          journal["journald<br/>logs"]
        end
      end
      subgraph pgsub["PostgreSQL subnet 10.42.2.0/24, delegated"]
        pg[("Flexible Server PostgreSQL 16<br/>private access, private DNS")]
      end
    end
    disk[("Managed data disk /srv/qod-data<br/>either local mode")]
    blob[("Storage account, container ducklake<br/>ducklake_storage = s3")]
  end

  client -->|"31338 Flight SQL TLS<br/>flightsql_allowed_cidrs"| pip
  op -->|"22 SSH, tunnel to 20900<br/>operator_cidr"| pip
  pip --> mgr
  mgr --> qn
  qn -->|"spill"| scratch
  mgr -->|"5432 catalog"| pg
  qn -->|"5432 catalog"| pg
  mgr -->|"127.0.0.1:5432"| lpg
  lpg --> disk
  qn -->|"az://ducklake/qod"| blob
  qn -->|"/srv/qod-data/ducklake"| disk
  mgr -.->|"connection string"| blob
  vm -->|"egress, private mode"| nat
  mgr -.->|"logs"| journal
```

The default setup (`s3`, `managed`, `public`):

```
                               Internet
                                  |
             allowed CIDRs --+-- operator_cidr (SSH; 20900 too with rest_ui_public)
                                 |               |
                                 v               v
+------------------------------------------------------------+
| Resource group <prefix>-rg, VNet 10.42.0.0/16              |
|                                                            |
|  +------------------------------------------------------+  |
|  | manager VM (static public IP, NSG on its subnet)     |  |
|  |                                                      |  |
|  | FlightSQL :31338 (TLS) -- allowed CIDRs only         |  |
|  | REST      :20900       -- closed, SSH tunnel         |  |
|  |                                                      |  |
|  | quack-on-demand.service (systemd, Docker image)      |  |
|  | scratch: NVMe, temp disk or OS disk (DuckDB spill)   |  |
|  +------------------------------------------------------+  |
|                      |  delegated subnet, private DNS      |
|                      v                                     |
|      +----------------------------------------------+      |
|      | PostgreSQL Flexible Server (catalog)         |      |
|      | private access only, no public endpoint      |      |
|      +----------------------------------------------+      |
|                                                            |
|      +----------------------------------------------+      |
|      | Storage account, container "ducklake"        |      |
|      | dedicated to this deployment                 |      |
|      +----------------------------------------------+      |
+------------------------------------------------------------+
```

With the default setup the VM holds no durable state: the catalog lives in
Flexible Server and the data in the Blob container
(`az://ducklake/qod`). Either local mode moves that state onto the persistent
managed disk instead, which survives a VM replacement but is destroyed by
`terraform destroy`. Local NVMe or the temp disk on the VM is scratch only.

## Usage

Credentials come from the environment, never from tfvars: `az login` (or a
service principal through `ARM_CLIENT_ID`, `ARM_CLIENT_SECRET`,
`ARM_TENANT_ID`), plus `ARM_SUBSCRIPTION_ID`, which azurerm 4.x requires.

```bash
cd single-node
export ARM_SUBSCRIPTION_ID=$(az account show --query id -o tsv)
cp terraform.tfvars.example terraform.tfvars   # operator_cidr, flightsql_allowed_cidrs, ssh_public_key, admin_password
terraform init
terraform apply
```

Flexible Server is the long pole of the apply. Then:

```bash
IP=$(terraform output -raw manager_public_ip)    # network_mode = "private": manager_private_ip
ssh ubuntu@"$IP" 'sudo cloud-init status --wait && systemctl is-active quack-on-demand'
ssh -f -N -L 20900:localhost:20900 ubuntu@"$IP"  # REST/UI is never public by default
terraform output -raw flightsql_endpoint         # FlightSQL, TLS (self-signed unless tls_mode = "provided")
```

FlightSQL is closed until `flightsql_allowed_cidrs` lists your ranges. With
`ducklake_storage = "local"` create DuckLake databases under
`/srv/qod-data/ducklake/<name>`; with Blob storage under
`az://ducklake/<name>`.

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
(`QOD_ADMIN_PASSWORD`, `QOD_AZURE_CONNECTION_STRING`,
`QOD_PG_PASSWORD`). They are in the Terraform state too: keep it private.

**Managed PostgreSQL user:** QoD connects as the Flexible Server
administrator `qodadmin`, a member of `azure_pg_admin` with CREATEDB (QoD
creates one database per tenant-db). The `postgres` maintenance database QoD
creates tenant databases from exists on every Flexible Server.

**Blob storage credential:** QoD authenticates with the storage account
connection string. Its key is account-wide, which is why the account holds
nothing but this deployment's container.

**Upgrade in place** (no rebuild): set `QOD_VERSION=<new>` in
`/etc/quack-on-demand.env` and `sudo systemctl restart quack-on-demand`; the
unit pulls the new image tag once. Set the same `qod_version` in
`terraform.tfvars` too: a later rebuild runs whatever tag Terraform renders
into cloud-init, and changing `qod_version` there replaces the VM.

**Logs:** `sudo journalctl CONTAINER_NAME=qod-manager -f` for QoD itself,
`sudo journalctl -u quack-on-demand` for the unit (preflight, database wait,
image pull). Local PostgreSQL runs as the `qod-postgres` unit
(`sudo journalctl CONTAINER_NAME=qod-postgres`).

**Rebuild:** `terraform apply -replace=module.instance.azurerm_linux_virtual_machine.qod`.
The static public IP is kept; the data disk (local modes) is reattached as
is. Nothing backs the data disk up: snapshot it yourself
if you run a local mode:

```bash
az snapshot create --resource-group "$(terraform output -raw resource_group)" \
  --name "qod-data-$(date +%Y%m%d)" --source "$(terraform output -raw data_disk_id)"
```

**Teardown:** `terraform destroy` removes the resource group content,
including Flexible Server, the storage
account with its data, and the data disk, with no snapshot.

## Status

`terraform validate` and `terraform test` (10 runs against mock providers,
covering the setup options and the input guards) pass. A real-subscription
`terraform apply` has not been run yet: the data disk device paths, the
scratch disk detection, Flexible Server private access, the NAT gateway
egress and the Docker daemon settings are only proven by one. Treat this
stack as ready for a first real apply, not as a validated production
deployment.
