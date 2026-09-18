# Porting to a second sovereign cloud (DR-5, FR-9)

FR-9 requires provider-specific resources to live in a single file or
submodule so that porting to a second sovereign cloud is a bounded change,
targeted at under one day of work. This stack already meets that structurally:
everything OVH-specific is confined to the five directories under
`terraform/modules/` (`network`, `security`, `postgres`, `s3`, `instance`).
Those five directories, and nothing else, are the entire provider surface.

This walks through porting to **3DS Outscale** as the worked example, a
second EU/French sovereign cloud with its own Terraform provider
(`outscale/outscale`) and its own OpenAPI-style compute/network model
distinct from OVH's OpenStack-plus-OVH-API mix.

## What changes, module by module

### `modules/network`

| OVH resource | Outscale equivalent |
| --- | --- |
| `ovh_cloud_project_network_private` | `outscale_net` |
| `ovh_cloud_project_network_private_subnet_v2` | `outscale_subnet` |

Same shape: one private network, one subnet, no gateway attached to it, so
the DB-facing NIC has no route to the internet (FR-2 carries over unchanged).

### `modules/security`

| OVH resource | Outscale equivalent |
| --- | --- |
| `openstack_networking_secgroup_v2` | `outscale_security_group` |
| `openstack_networking_secgroup_rule_v2` (one per rule: FlightSQL per-CIDR, SSH, REST/UI) | `outscale_security_group_rule` (one per rule, same per-CIDR `for_each` shape) |

The rule set itself (deny-by-default, FlightSQL open only to
`flightsql_allowed_cidrs`, SSH and conditionally REST/UI open only to
`operator_cidr`) is provider-independent; only the two resource types change.

### `modules/postgres`

This is the one module where the swap is not mechanical. OVH's managed
PostgreSQL (`ovh_cloud_project_database`, plan `essential`) has no direct
Outscale equivalent: Outscale does not currently offer a first-party managed
PostgreSQL DBaaS product comparable to OVH's Public Cloud Databases. Two
paths:

- **The provider's managed PG**, if and when one exists (check current
  Outscale marketplace and partner offerings; a managed PostgreSQL add-on
  from a third party running on Outscale is not the same guarantee as a
  first-party service and needs its own review).
- **A self-managed fallback**: a second `outscale_vm` running PostgreSQL
  directly, on the private network, with `pg_hba.conf` restricted to the
  manager VM's private IP.

This is also where FR-3 and FR-4 (DNS name, not IP; provider's real default
port, not a hardcoded `5432`) need re-deriving: a self-managed Postgres VM
has neither a provider-issued DNS name nor a provider-chosen port, so the
module must supply its own (a private DNS record or the VM's private IP
under a documented exception to FR-3, and whatever port the operator
configures Postgres to listen on, conventionally 5432 but no longer
"the provider's default" in the FR-4 sense since there is no managed service
setting it).

### `modules/s3`

| OVH resource | Outscale equivalent |
| --- | --- |
| `ovh_cloud_project_storage` (bucket) | `outscale_oos_bucket` |
| `ovh_cloud_project_user` + `ovh_cloud_project_user_s3_credential` + `ovh_cloud_project_user_s3_policy` | `outscale_access_key` (scoped to a dedicated EIM user rather than the account root, mirroring SR-5's one-bucket policy) |

OOS is S3-compatible, same as OVH's object storage, so the DuckLake side of
QoD (which only ever speaks the S3 API) does not care which provider is
behind the endpoint.

### `modules/instance`

| OVH resource | Outscale equivalent |
| --- | --- |
| `openstack_compute_keypair_v2` | `outscale_keypair` |
| `openstack_compute_instance_v2` | `outscale_vm` |

`user_data` (the rendered cloud-init script) passes straight through:
Outscale VMs accept cloud-init user data the same way OVH's OpenStack-based
instances do, on the same Ubuntu-family images.

## What moves unchanged

The cloud-init template
(`terraform/templates/cloud-init.sh.tftpl`), the `/etc/quack-on-demand.env`
contract, the `quack-on-demand.service` systemd unit, the `qod-preflight` and
`qod-wait-for-db` scripts, `test/smoke.sh`, and `docs/quickstart.md` /
`docs/hardening.md` / this document all move to a second provider without
edits, with two narrow exceptions baked into the template by variable, not
by provider-specific logic:

- **S3 endpoint, region, URL style and SSL flag** (FR-15): these come in as
  template variables (`s3_endpoint`, `s3_region`, and the hardcoded
  `QOD_S3_URL_STYLE=vhost` / `QOD_S3_USE_SSL=true` lines). Confirm Outscale
  OOS uses the same vhost-style URLs OVH's S3 endpoint does; if it needs
  path-style instead, that is a one-line change to the template, not a new
  template.
- **The database endpoint and port derivation** (FR-3/FR-4): `pg_host` and
  `pg_port` are `modules/postgres` outputs consumed by `main.tf` exactly as
  today; only how that module computes them changes (a provider-issued DNS
  name and port and endpoint attribute lookup for a managed path, or a fixed
  private IP and configured port for the self-managed fallback).

## Target and what breaks it

With a managed PostgreSQL equivalent available, porting to Outscale is a
same-shape swap in four of the five modules plus the two narrow template
exceptions above: comfortably under one day of work, matching FR-9's target,
since nothing about the cloud-init script, the systemd unit, the security
posture (SR-1 through SR-6), or the smoke test needs to change.

**What would break that target:** the absence of a managed PostgreSQL
service. Standing up Postgres on a second VM is a materially bigger lift
than swapping a resource type, and it changes the durability story, not just
the effort estimate: OVH's `essential` plan already carries automated
backups from a provider that operates PostgreSQL as its job. A self-managed
instance starts with none of that. It needs its own backup schedule (for
example `pg_dump` or `pg_basebackup` to the OOS bucket on a cron), its own
patching cadence, and its own answer to what happens when that second VM is
lost, none of which is "verified, not assumed" the way FR-7's teardown
check or the managed cluster's backup retention is. Porting to a provider
without managed PostgreSQL is the one path that turns this from a
configuration change into a design change.
