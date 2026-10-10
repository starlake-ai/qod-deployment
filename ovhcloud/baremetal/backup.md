# Backup and restore: QoD on OVHcloud bare metal

The host holds no durable QoD state. Three things need protecting: the QoD
manifest, the managed PostgreSQL, and the Object Storage buckets. Everything
below runs on the server as root unless noted.

## 1. QoD manifest (tenants, databases, pools, roles, users)

Export after every provisioning change and keep the file outside the host:

    sudo bash -c 'QOD_MANAGER_URL=http://127.0.0.1:20900 \
      QOD_API_KEY="$(grep ^QOD_API_KEY= /etc/qod/qod.env | cut -d= -f2-)" \
      qod manifest export --out /root/qod-manifest-$(date +%F).yaml'

Without `--out` the YAML goes to stdout. Restore with
`qod manifest import <file>` (or `-` for stdin), same two variables.

Caveats:

- The manifest has no secrets, no managed-storage entries and no PATs. Managed
  databases come back through their catalogs (section 2). PATs must be re-minted.
- Import prunes: sibling objects that the file no longer lists under a parent it
  contains are removed. Import only a complete, recent export.

## 2. Managed PostgreSQL (control plane `qod` and one database per tenant-db)

OVHcloud Public Cloud Databases take automated daily backups with point-in-time
recovery (PITR). Retention depends on the plan: check it in the Control Panel.
The DuckLake catalogs are what make the parquet readable: losing them loses the data.

Restore: in the Control Panel, fork or restore the cluster to a point in time,
put the new private hostname and port in `QOD_PG_HOST` and `QOD_PG_PORT` in
`/etc/qod/qod.env`, then `sudo /opt/qod-deploy/preflight.sh` and
`sudo systemctl restart qod-manager`. Never point an existing catalog at another
data path. Also update the cluster's authorised IPs (vRack subnet only).

## 3. Object Storage buckets

- Data and managed buckets keep versioning OFF (QoD purges must really delete;
  smoke check S3 verifies the managed root).
- Protection against loss comes from DuckLake snapshots (time travel, undrop,
  restore within the retention window) and, if required, from OVHcloud Object
  Storage replication to a second region, configured per bucket.
- Lifecycle: no expiration rule on either bucket. QoD maintenance owns deletion.

## Rebuilding the host

1. Order a new server and attach it to the vRack.
2. Clone this repo, put `/etc/qod/qod.env` back from your secret store (mode 600,
   owner `qod:qod`; `install.sh` fixes both), then run `install.sh`,
   `/opt/qod-deploy/preflight.sh` and `systemctl start qod-manager`. Pools come
   back from the control plane.
3. `/opt/qod-deploy/provision-demo.sh` is a no-op on an existing control plane.
4. Update the DNS A record if the public IP changed, and the managed PG authorised IPs.

## Rotating the Grafana admin password

`GF_SECURITY_ADMIN_PASSWORD` (in `/etc/grafana/grafana-qod.env`, mode 600,
root) only applies on Grafana's first start. To rotate later, reset it with the
Grafana CLI, reading the value from the env file through stdin so it never
appears on a command line:

    sudo bash -c 'grep ^GF_SECURITY_ADMIN_PASSWORD= /etc/grafana/grafana-qod.env | cut -d= -f2- \
      | grafana cli --homepath /usr/share/grafana admin reset-admin-password --password-from-stdin'

Check first that your Grafana build has the flag:
`grafana cli admin reset-admin-password --help`. If it does not, the only
alternative is the positional `reset-admin-password <password>` form, which
exposes the password in `ps` for the duration of the call; on a single-admin
host that is the lesser evil, but prefer upgrading Grafana. Do not change
the password in the Grafana UI only: the env file would then drift.

Order of operations:

1. Set the new value as `QOD_DEPLOY_GRAFANA_ADMIN_PASSWORD` in `/etc/qod/qod.env`
   (12+ characters, `validate_env` enforces it).
2. Re-run `sudo ./observability/install-observability.sh`: it rewrites
   `/etc/grafana/grafana-qod.env` with the new value.
3. Run the CLI reset above (it reads the rewritten env file).
