# Operations: running the OVHcloud single-node deployment day to day

This covers what happens after `terraform apply` succeeds: who owns what, what
loss of the VM means, how to upgrade, how to retrieve and rotate secrets, how
maintenance and memory tuning work, and how to tear the stack down cleanly.
For the security mechanisms behind each default, see
[`docs/hardening.md`](hardening.md). For first setup, see
[`docs/quickstart.md`](quickstart.md).

## Ownership split (DR-2)

| The customer owns | Starlake never has |
| --- | --- |
| The OVHcloud account and billing | Access to the OVHcloud account |
| The VM: its OS patching, its uptime, SSH access to it | Access to the VM |
| All credentials: admin password, API key, session JWT secret, S3 access key, database password | Access to any credential |
| Network policy: `operator_cidr`, `flightsql_allowed_cidrs`, `rest_ui_public` | Network access to the deployment |
| Backups of the managed PostgreSQL database: OVH's automatic backups and their retention window | Access to a backup |
| The data: the DuckLake objects in the bucket and the PostgreSQL catalog | Access to the data |

The artifact itself, this Terraform stack and the QoD binary it installs, is
Apache-2.0 licensed and phones nothing home: there is no telemetry, no
callback, and no path by which Starlake learns this deployment exists, let
alone what is in it. Everything above (account, VM, credentials, data) is
provisioned into the customer's own OVHcloud project and stays there.

## No-HA statement and rebuild (DR-3)

This is a single-node deployment by design (the spec's explicit no-HA
posture, matching the managed PostgreSQL `essential` plan, which is also one
node). Losing the VM:

- **Stops the service.** No FlightSQL queries, no REST/UI, until the VM is
  rebuilt.
- **Loses no data.** The VM holds no durable state (FR-2/AC-3): DuckLake data
  lives in the S3 bucket, the catalog lives in managed PostgreSQL, and both
  survive the VM's disappearance untouched.

**Rebuild:**

```bash
terraform apply -replace=module.instance.openstack_compute_instance_v2.qod
```

Expected downtime is around 10 minutes: image boot, cloud-init (uv install,
pinned QoD install, systemd unit), then `qod-wait-for-db` before the service
comes up.

**The public IP changes on rebuild.** OVH's Ext-Net hands the instance a
directly-routed public IP with no floating IP and no router in front of it,
so the address is instance-bound, not stack-bound. After a rebuild:

```bash
terraform output manager_public_ip
```

and update whatever points at the old IP. Front the deployment with a DNS
name from day one if an IP change mid-incident would otherwise break clients
or bookmarks; DNS is the stable handle here, not the IP and not a Terraform
output that never changes.

**Managed PostgreSQL loss** is covered by OVH's automated backups on the
`essential` plan. Restoring is a Control Panel / API operation against the
cluster (`ovh_cloud_project_database.pg`), not a Terraform operation; see
OVH's Public Cloud Databases documentation for the restore procedure and
confirm the retention window for the plan in use before relying on it.

## Upgrades (FR-20)

The documented path does not require re-running Terraform:

1. Stop the service:

   ```bash
   ssh ubuntu@"$IP" sudo systemctl stop quack-on-demand
   ```

2. Install the new pinned version as the `qod` user:

   ```bash
   ssh ubuntu@"$IP" sudo -Hu qod /usr/local/bin/uv tool install "qod==<new-version>"
   ```

3. Edit `QOD_VERSION` in `/etc/quack-on-demand.env` on the host to the same
   `<new-version>`.

4. Start the service:

   ```bash
   ssh ubuntu@"$IP" sudo systemctl start quack-on-demand
   ```

**Alternative path:** setting `qod_version` in `terraform.tfvars` and running
`terraform apply` also gets you a new version, but cloud-init only runs once
at boot, so this works by replacing the instance (a new VM, a fresh
cloud-init run) rather than upgrading in place. Both paths are valid; the
env-file path above is the one that avoids a rebuild and its downtime.

## Secrets retrieval and rotation

**Retrieval.** No secret is ever a Terraform output (SR-6, AC-8); read any of
them from the host:

```bash
ssh ubuntu@"$IP" sudo grep '^QOD_ADMIN_PASSWORD=' /etc/quack-on-demand.env
ssh ubuntu@"$IP" sudo grep '^QOD_API_KEY=' /etc/quack-on-demand.env
ssh ubuntu@"$IP" sudo grep '^QOD_S3_ACCESS_KEY_ID=\|^QOD_S3_SECRET_ACCESS_KEY=' /etc/quack-on-demand.env
```

**Rotate the admin password:** edit `QOD_ADMIN_PASSWORD` in
`/etc/quack-on-demand.env` on the host, then restart the service. The
password is re-hashed at boot, so a plain edit plus restart is the whole
procedure:

```bash
ssh ubuntu@"$IP" sudo systemctl restart quack-on-demand
```

Also update `admin_password` in `terraform.tfvars` so a future instance
rebuild (for example, an S3 credential rotation, which also replaces the
instance, or a plain `-replace` of the instance) does not silently revert the
password via cloud-init.

**Rotate the S3 credential:** this one is Terraform-driven, because the
credential is an OVH resource, not a file QoD generates:

```bash
terraform apply -replace=module.s3.ovh_cloud_project_user_s3_credential.s3
```

This replaces the deprecated `terraform taint` flow. The replace forces a
new access key and secret on the next apply. Because the new pair only
reaches the VM through the cloud-init template, `terraform apply` also
replaces the instance (a fresh cloud-init run with the new credential baked
into `/etc/quack-on-demand.env`), so plan for the same downtime as an
instance rebuild above and expect the public IP to change.

## Patching (hardening.md)

OS security updates are the customer's responsibility: the base image and
its packages are not kept patched by this deployment. Apply updates on your
organization's security cadence with `sudo apt update && sudo apt upgrade`
on the host. When a kernel update lands, reboot the VM; the service comes
back automatically via systemd and the VM holds no durable state, so a
reboot is safe. Unattended-upgrades is deliberately not preinstalled; auto
updates can mask kernel-level changes. See hardening.md for the security
posture this stack provides.

## Maintenance (FR-17, OQ-4)

QoD's maintenance scheduler (compaction, snapshot expiry, orphan file
cleanup) is on by default: `QOD_MAINT_ENABLED` in `/etc/quack-on-demand.env`
tracks the `maintenance_enabled` Terraform variable (default `true`), with
`QOD_MAINT_MIN_INTERVAL_MIN` (from `maintenance_min_interval_min`, default 30)
bounding how often the same database can be swept.

Per-tenant-database policies (retention, compaction, cleanup grace period)
are set with the QoD CLI, not Terraform:

```bash
uvx qod maintenance policy-upsert --tenant <tenant> --db <db> \
  --scope-kind tenantdb --enabled --retention-days <n> \
  --compaction-enabled --cleanup-grace-days <n> --orphan-min-age-days <n>
```

**Do not assume cleanup worked.** Verify reclamation by watching the bucket's
object count and size before and after a maintenance run, the same check
`test/smoke.sh` performs:

```bash
read -rs -p "admin password: " QOD_SMOKE_ADMIN_PASSWORD && export QOD_SMOKE_ADMIN_PASSWORD
../test/smoke.sh --only AC7
```

Run from `ovhcloud/terraform/`, same as any other `smoke.sh` invocation
(see `docs/quickstart.md`). Note that AC7 operates on the smoke test's own
fixtures (tenant `smoke`, database `lake`, table `smoke_t` created by AC2),
so it must run after or together with AC2 (for example, `--only AC2,AC7`),
not standalone against a fresh deployment, and does not exercise a
customer's real tenant.

AC-7 fails loudly (`OQ-4 ALERT: maintenance ran but reclaimed nothing; do not
trust cleanup`) if a maintenance run completes without the bucket's object
count or total size going down. Treat that alert as a real problem, not a
flaky test: it means the maintenance policy ran but space was not actually
reclaimed, and the bucket accounting, not the maintenance run's exit code,
is the source of truth for "did cleanup happen."

## Memory tuning (FR-16)

`duckdb_memory_fraction` (default 0.6) sets DuckDB's `memory_limit` as a
fraction of host RAM, computed at boot from `/proc/meminfo` and written into
`/etc/quack-on-demand.env` as part of the `dbInitSql` value:

```
dbInitSql=SET memory_limit='<fraction * MemTotal>MiB'; SET temp_directory='<scratch>/duckdb-tmp';
```

This is a default applied when a tenant database is created without its own
`--init-sql`. **A tenant database created with its own `--init-sql` overrides
`dbInitSql` entirely**, not just the parts it touches: such a database gets
none of the host-derived `memory_limit` or `temp_directory` unless the
`--init-sql` it was created with restates them itself. When customizing
`--init-sql` for a tenant database, always include an explicit
`SET memory_limit=...` line, or that database runs without a memory ceiling
and large queries can trigger the OOM killer instead of spilling to scratch.

## Tenant-db creation caveat

If `qod database create` fails with a permissions error on `CREATE DATABASE`,
the managed PostgreSQL service user (`qod`, created by
`ovh_cloud_project_database_postgresql_user`) lacks the `CREATEDB` privilege
needed to create the `<tenant>_<name>` database QoD expects to own. Work
around it by pre-creating that database yourself and retrying:

- In the OVH Control Panel, on the database cluster's Databases tab, or
- With Terraform, using `ovh_cloud_project_database_database` (the same
  resource type `modules/postgres/main.tf` uses for the `qod` control-plane
  database), naming it `<tenant>_<name>`.

Then re-run `qod database create` for that tenant/name; QoD connects to the
now-existing database instead of trying to create it.

## Teardown (FR-7)

Full teardown is a deliberate two-step, not a single `terraform destroy`,
because the database carries deletion protection by default
(`db_deletion_protection = true`):

```bash
# 1. Disable deletion protection and apply
#    (edit terraform.tfvars: db_deletion_protection = false)
terraform apply

# 2. Destroy
terraform destroy
```

**After destroy, verify nothing is orphaned.** FR-7 is "verified, not
assumed": do not take a clean `terraform destroy` exit code as proof by
itself.

```bash
openstack server list
openstack security group list
```

Both should show none of this stack's resources (`<name_prefix>-manager`,
`<name_prefix>-edge`, and so on). Also check the OVH Control Panel's
Databases and Object Storage pages directly: both should show no cluster and
no bucket for this stack. The S3 bucket is emptied by the provider as part of
destroy; if object lock were ever enabled on this bucket, locked objects
would block that emptying and leave an orphaned, non-destroyable bucket, so
object lock must not be turned on here.

Record the verification (not just the `terraform destroy` output) in the
partnership runbook. "Verified, not assumed" means the three checks above
ran and came back clean, written down, not that the command returned exit 0.

## Logs

```bash
ssh ubuntu@"$IP" journalctl -u quack-on-demand -f
```
