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

Under [Architecture](#architecture), the ASCII sketch shows the default
(`s3`, `managed`, `public`); the Mermaid diagram also shows the other options.

Layout: [`single-node/`](single-node/) is the single-VM stack described
here, [`fleet/`](fleet/) a multi-VM fleet (2+ managers, N workers, behind a
load balancer), [`kubernetes/`](kubernetes/) QoD on Managed Kubernetes (MKS),
and [`modules/`](modules/) the provider modules they use.

## Architecture

Clients reach the manager VM on 31338, from `flightsql_allowed_cidrs` only.
The operator uses SSH from `operator_cidr` and tunnels 20900, unless
`rest_ui_public` opens it. By default the catalog is the managed PostgreSQL
on the private network, and the data is the bucket, with S3 keys scoped to
it. Edges that name a variable are the other options.

```mermaid
flowchart LR
  clients(["Clients<br/>flightsql_allowed_cidrs"])
  operator(["Operator<br/>operator_cidr"])
  subgraph ovh["OVHcloud Public Cloud project"]
    extnet["Ext-Net public IP + security group<br/>(network_mode = public)"]
    subgraph vrack["Private network, vRack VLAN 142, 10.42.0.0/24"]
      subgraph vm["Manager VM, b3-16 (i1 flavors add NVMe)"]
        mgr["qod-manager container<br/>systemd, host network"]
        scratch["DuckDB spill<br/>local NVMe or root disk"]
        localpg[("Local PostgreSQL container<br/>127.0.0.1 only")]
        journal["journald<br/>container logs"]
      end
      pg[("OVH managed PostgreSQL 16<br/>catalog, no public endpoint")]
      gw["Public Cloud Gateway<br/>(network_mode = private)"]
    end
    vol[("Block Storage volume<br/>/srv/qod-data")]
    s3[("Object Storage bucket<br/>DuckLake data")]
    s3user["S3 user + static keys<br/>policy: this bucket only"]
  end

  clients -->|"31338 Flight SQL (TLS)"| extnet
  operator -->|"22 SSH, tunnel to 20900 REST/UI<br/>20900 direct if rest_ui_public"| extnet
  extnet --> mgr
  mgr -->|"catalog, TLS"| pg
  mgr -->|"postgres_mode = local"| localpg
  localpg --> vol
  mgr -->|"ducklake_storage = local"| vol
  mgr -->|"ducklake_storage = s3<br/>S3 HTTPS"| s3
  mgr --> scratch
  mgr -->|"egress, private mode"| gw
  s3user -.->|"keys in /etc/quack-on-demand.env"| mgr
  mgr -.->|"logs"| journal
```

```
                               Internet
                                  |
             allowed CIDRs --+-- operator_cidr (SSH; 20900 too with rest_ui_public)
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

## Upgrading an existing state

In December 2026 the OVH API stopped accepting two values the modules used to
send. New applies are not affected. A state written before this must be
migrated once, for this stack, the fleet and the MKS stack alike:

- The private subnet now takes the regional OpenStack UUID of its network as
  `network_id`, not the `pn-<n>_<vlan>` id. The API answers 404 for an
  existing subnet read through the `pn-` id. A refresh then drops the subnet
  from the state silently, and the plan offers to create a second one.
- The bucket's region now goes to the API in upper case (`GRA`). The API
  refuses `gra` with 400 `Invalid region parameter`, so the refresh fails.

Both attributes force replacement, so a plan run before the migration may
propose replacing the subnet, the bucket and everything that depends on the
subnet (database nodes, gateway, VMs or the MKS cluster). **Migrate first,
and never apply or "fix" such a plan.** The migration rewrites the state, and
it is the only supported path:

```bash
terraform state pull > before.tfstate          # keep it as a backup
jq -f ../modules/state-migration.jq before.tfstate > migrated.tfstate \
  && terraform state push migrated.tfstate
terraform plan                                   # expect no change to the subnet or bucket
```

The fleet and MKS stacks use `../modules/state-migration.jq` from their
directory too. jq stops with an error, and nothing is pushed, when a subnet's
network or region has no OpenStack id in the state or a bucket id is
malformed.

Do not use `terraform state rm` plus `terraform import` for the subnet: the
provider's read does not restore its `name`, which then forces a
replacement.

**The `avnadmin` password.** Before December 2026 the postgres module never
asked the provider to reset `avnadmin`'s password, so a state written then
may hold an **empty** password. Check it, then recover:

```bash
terraform state show 'module.postgres.ovh_cloud_project_database_postgresql_user.admin' | grep password
# single-node: 'module.postgres[0].ovh_cloud_project_database_postgresql_user.admin'
terraform apply -replace='module.postgres.ovh_cloud_project_database_postgresql_user.admin'
```

The provider's delete of `avnadmin` only removes it from the state (no API
call), and the create adopts the existing admin and resets its password,
because `password_reset` is set. Changing the `password_reset` value instead
does nothing: the module ignores later changes to it. The new password then
reaches QoD as follows:
- single-node: the VM is replaced, because the password is in its `user_data`;
- fleet: the VMs ignore `user_data` changes, so replace them too
  (`-replace='module.vms.openstack_compute_instance_v2.vm[0]'`, one per VM);
- MKS: the `qod-postgres` Secret is updated; restart the managers so they
  read it (`kubectl -n qod rollout restart deployment/qod-quack-on-demand`).

## Status

`terraform validate` and `terraform test` (11 runs against mock providers,
covering the setup options and the input guards) pass. A real-account
`terraform apply` of this stack has not been run yet. The volume device
discovery, the private-mode gateway and config drive, the Docker daemon
settings and the creation of the `postgres` database are only proven by one.
Treat this stack as ready for a first real apply, not as a validated
production deployment.

The shared modules it uses are proven live by the MKS stack
([kubernetes](kubernetes/README.md#tests), 2026-12-02): the subnet on the
network's OpenStack UUID, the bucket in the upper-case region, and the
`avnadmin` password reset at creation.

Follow-up, not verified: this stack and the fleet pass their OpenStack region
(`GRA11`) as the database node's region. The API lists PostgreSQL only per
datacenter (`GRA`, `SBG`...), and the MKS stack maps its region to the
datacenter for that reason. These two stacks may need the same mapping.
