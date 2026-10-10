# Spec: QoD reference deployment on OVHcloud

Status: ready for implementation
Owner: Hayssam (Starlake AI)
Target: a live, documented, reproducible QoD deployment on OVHcloud, usable as the reference for the Open Trusted Cloud application and for customers who self-host QoD in their own OVHcloud account.

---

## 1. Goal

Ship one supported, opinionated way to run Quack on Demand (QoD) on OVHcloud, end to end:

1. A customer (or we) can go from an empty OVHcloud account to a governed DuckLake endpoint by following one docs page and running a handful of idempotent scripts.
2. We run one instance of it ourselves, publicly reachable, as the live demo behind the OVHcloud partnership pitch.

Success is measured by the acceptance criteria in section 9, not by the amount of automation.

## 2. Context and constraints

- QoD is self-hosted. The customer runs it in their own OVHcloud account. No Starlake control plane, no hosted/PaaS offering in this scope.
- First supported shape: **bare metal, native install, no Docker**. QoD runs stateless; all durable state lives in OVHcloud managed services.
- Durable state:
  - **Control plane and DuckLake catalogs**: OVHcloud Public Cloud Databases for PostgreSQL (managed).
  - **Data files (Parquet)**: OVHcloud Object Storage (S3-compatible).
- Everything stays in one OVHcloud region and inside a vRack private network where possible.
- House style for all docs and comments: no em dashes or en dashes; use commas, colons or periods.

## 3. Non-goals (explicitly out of scope)

- Kubernetes (OVHcloud Managed Kubernetes) packaging. Comes later via the Helm chart work.
- Docker-based deployment on OVHcloud.
- Hosted or multi-customer offering run by Starlake.
- OVHcloud Marketplace packaging and billing.
- Customer-managed keys via OVHcloud KMS (KMIP). Note it as future work only.
- SecNumCloud qualification work.
- Any change to QoD's enforcement path. This spec is deployment only; if a code change seems needed, open an issue and stop, do not add a second enforcement path.

## 4. Target architecture

```
                      Internet
                         |
          +--------------+------------------------------+
          |  OVHcloud bare metal server (Ubuntu LTS)    |
          |                                             |
          |  Caddy (TLS)  :443  ->  127.0.0.1:20900     |  admin UI + REST + MCP
          |  QoD Flight SQL edge  :31338 (TLS)          |  JDBC / ADBC / ODBC / BI
          |  QoD Quack front door :9494  (TLS)          |  DuckDB ATTACH
          |                                             |
          |  QoD manager (JVM, -Xmx2g, systemd)         |
          |   +-- Quack nodes (local runtime, children) |  ports 21900-22500, loopback only
          |  Fast local NVMe: /fastdisk/duckdb-tmp      |  DuckDB spill
          +--------------+------------------------------+
                         | vRack private network
          +--------------+------------------+
          | Public Cloud Databases          |
          | for PostgreSQL (managed, TLS)   |  control plane db "qod" + one db per tenant-db
          +---------------------------------+

          OVHcloud Object Storage, same region
          https://s3.<region>.io.cloud.ovh.net   bucket per environment, SigV4, HTTPS
```

Runtime: `QOD_RUNTIME_TYPE=local` (nodes are child processes of the manager). A second phase (section 8, Phase 3) adds the fleet variant with several bare metal servers.

### OVHcloud building blocks

| Need | OVHcloud service | Notes |
|---|---|---|
| Compute | Bare metal server (Advance or Scale range) | Linux. Size per QoD guidance: about 1 vCPU : 4 GiB RAM per node, manager gets 2 CPUs and a 2 GiB heap. Local NVMe for spill. |
| Catalog + control plane | Public Cloud Databases for PostgreSQL, version 16+ | Attach to the vRack (private network). TLS is mandatory on all connections. Incoming connections are blocked until IPs or subnets are authorised. Default admin user is `avnadmin`. |
| Data | Object Storage (S3 API) | Endpoint `https://s3.<region>.io.cloud.ovh.net`, region in lower case (e.g. `gra`), signature v4. Both path style and virtual-hosted style are supported. |
| Private network | vRack | Connects bare metal and Public Cloud Databases. |
| Encryption at rest (storage side) | Object Storage SSE-OMK | Defense in depth, on top of QoD's own encryption at rest. |

## 5. QoD configuration on OVHcloud

All settings are environment variables read by the manager. Ship them as `deploy/ovh/qod.env.example`, loaded by the systemd unit through `EnvironmentFile=`. The real file is `chmod 600`, owned by the `qod` service user.

```bash
# --- Control plane + default DuckLake metastore: OVHcloud managed PostgreSQL ---
QOD_PG_HOST=postgresql-xxxx.database.cloud.ovh.net   # private (vRack) hostname
QOD_PG_PORT=20184                                    # use the port OVHcloud shows, not 5432
QOD_PG_USER=qod                                      # must hold CREATEDB (see Phase 0)
QOD_PG_PASSWORD=change-me
QOD_PG_DBNAME=qod
PGSSLMODE=require                                    # managed PG refuses non-TLS (verify, Phase 0)

# --- Data files: OVHcloud Object Storage ---
QOD_DUCKLAKE_DATA_PATH=s3://qod-<env>-data/ducklake
QOD_S3_ENDPOINT=s3.gra.io.cloud.ovh.net
QOD_S3_REGION=gra
QOD_S3_URL_STYLE=vhost                               # confirm in Phase 0, fall back to path
QOD_S3_USE_SSL=true
QOD_S3_ACCESS_KEY_ID=change-me
QOD_S3_SECRET_ACCESS_KEY=change-me

# Optional: managed storage, QoD carves one prefix per tenant-db
QOD_MANAGED_STORE_ENABLED=true
QOD_MANAGED_STORE_ENDPOINT=https://s3.gra.io.cloud.ovh.net
QOD_MANAGED_STORE_REGION=gra
QOD_MANAGED_STORE_BUCKET=qod-<env>-managed           # versioning MUST be off
QOD_MANAGED_STORE_ACCESS_KEY_ID=change-me
QOD_MANAGED_STORE_SECRET_ACCESS_KEY=change-me
QOD_MANAGED_STORE_URL_STYLE=vhost

# --- Security ---
QOD_ACL_ENABLED=true
QOD_ADMIN_PASSWORD=change-me                         # first boot only, rotate after
QOD_API_KEY=change-me                                # pin, do not let it autogenerate
QOD_SESSION_JWT_SECRET=change-me-at-least-32-chars   # pin, sessions survive restarts
QOD_REQUIRE_ENCRYPTION=true                          # new databases must be encrypted
QOD_PUBLIC_BASE_URL=https://qod.<domain>
QOD_MGMT_PUBLIC_BASE_URL=https://qod.<domain>
QOD_SESSION_COOKIE_SECURE=true

# --- TLS on the data plane (same cert as Caddy, see section 6) ---
PROXY_TLS_ENABLED=true
PROXY_TLS_CERT_CHAIN=/etc/qod/tls/fullchain.pem
PROXY_TLS_PRIVATE_KEY=/etc/qod/tls/privkey.pem
QOD_QUACK_TLS_ENABLED=true                           # required for non-loopback DuckDB clients
QOD_QUACK_TLS_CERT_CHAIN=/etc/qod/tls/fullchain.pem
QOD_QUACK_TLS_PRIVATE_KEY=/etc/qod/tls/privkey.pem   # PKCS8

# --- Manager ---
QOD_ON_DEMAND_HOST=127.0.0.1                         # REST/UI only behind Caddy
JAVA_OPTS=-Xmx2g                                     # never more than 2g
```

Rules carried over from the QoD single-server production guide (do not relax them):

- The QoD Postgres user needs `CREATEDB`: QoD creates the control-plane database and one database per tenant-db.
- Never put credentials in database or pool `initSql` (stored unredacted). Engine settings only.
- Always set per-node `memory_limit`, `threads` and `temp_directory` before creating a pool. Nothing caps a node by default.
- Spill (`temp_directory`) on local NVMe, never on Object Storage.
- One Postgres metastore database per storage location; never re-point an existing catalog at another data path.
- Keep `QOD_NATIVE_CLIENT=true` (default).

Entry point: the docs still show `qod start` for production against an external Postgres, while `qod serve` is the newer entry point. **Use whichever command on `main` supports an external Postgres through `QOD_PG_*` without starting an embedded Postgres.** Confirm in Phase 0 and record the decision in the docs page. `QOD_PG_EMBEDDED` must stay false.

## 6. Network and TLS

| Port | Exposure | Purpose |
|---|---|---|
| 443 | Public | Caddy, terminates TLS, proxies to `127.0.0.1:20900` (UI, REST, MCP, SCIM) |
| 31338 | Public (or allowlisted CIDRs) | Flight SQL edge, TLS by QoD itself |
| 9494 | Public (or allowlisted CIDRs) | Quack front door, TLS by QoD itself |
| 20900 | Loopback only | Manager REST, reached through Caddy |
| `/metrics` on 20900 | Never public | Unauthenticated by design. Expose only to Prometheus over vRack or block in Caddy |
| 21900-22500 | Loopback only | Quack node ports (local runtime) |
| 22 | Allowlisted admin IPs | SSH |

- Host firewall: nftables (or ufw) with default deny inbound, rules above. Optionally mirror them in the OVHcloud Edge Network Firewall.
- Certificates: one certificate for `qod.<domain>`, obtained by Caddy (ACME). A deploy hook copies `fullchain.pem` and the PKCS8 key to `/etc/qod/tls/` (owned by `qod`, mode 600) and restarts `qod-manager` on renewal.
- Managed PostgreSQL: attach to the vRack, authorise only the vRack subnet. No public authorised IPs in the reference setup.
- Object Storage: reached over its HTTPS public endpoint. Credentials scoped to the deployment's buckets only (dedicated S3 user, not the project admin).

## 7. Deliverables

All under `deploy/ovh/` in the `quack-on-demand` repo, plus one docs page.

| File | Purpose |
|---|---|
| `README.md` | Short pointer to the docs page, file index |
| `qod.env.example` | Section 5, with comments |
| `install.sh` | Idempotent host bootstrap on Ubuntu LTS: create `qod` user, dirs (`/etc/qod`, `/var/lib/qod`, `/fastdisk/duckdb-tmp`), install `uv` and the pinned `qod` version, install Caddy, install firewall rules, install and enable systemd units. Safe to re-run. |
| `qod-manager.service` | systemd unit: `User=qod`, `EnvironmentFile=/etc/qod/qod.env`, `Restart=always`, `KillMode=control-group` so nodes stop with the manager, `LimitNOFILE` raised |
| `Caddyfile` | TLS on 443 to `127.0.0.1:20900`, blocks `/metrics` from public, sets `X-Forwarded-Proto` |
| `caddy-cert-hook.sh` | Copies renewed certs to `/etc/qod/tls/`, converts key to PKCS8 if needed, restarts the manager |
| `firewall.nft` | Rules from section 6 |
| `preflight.sh` | Checks before first boot: Postgres reachable over TLS from the host, user has CREATEDB, bucket exists and is writable, bucket versioning off on the managed root, DNS resolves, ports free, JVM/DuckDB will be provisioned. Exits non-zero with a clear message on each failure. |
| `provision-demo.sh` | Tenant `demo`, DuckLake database with managed storage and encryption, per-node budgets via `qod database update --init-sql`, pool of dual nodes sized from host RAM, TPC-H sample load, roles `analyst` (read, with one row policy and one column mask) and `engineer` (read/write), demo users |
| `smoke-test.sh` | Runs every check in section 9 that can be automated, prints PASS/FAIL per check |
| `backup.md` | What to back up (QoD manifest export, managed PG automated backups, bucket lifecycle) and how to restore |
| `docs: qod/operating/deploy-ovhcloud.md` | Public docs page in `starlake-docs`: prerequisites, ordering the OVHcloud resources (Control Panel steps), running the scripts, connecting clients, operating notes. Add it to the Operating > Deployment sidebar. |

Implementation notes:

- Bash with `set -euo pipefail`, shellcheck clean.
- No secrets in the repo, in script arguments, or in logs. Secrets come only from `/etc/qod/qod.env`.
- Pin the `qod` version in `install.sh`; upgrading is a deliberate edit.
- Do not reimplement anything QoD already does (cert generation, DB creation, node supervision).

## 8. Phases

### Phase 0: spike on a real OVHcloud account (blocking, do first)

Answer each question with evidence (command + output) in `deploy/ovh/PHASE0.md`. Stop and report if any answer is "no".

1. Does `avnadmin` on Public Cloud Databases for PostgreSQL have `CREATEDB`, and can it create a dedicated `qod` role with `CREATEDB`?
2. Does the manager's JDBC connection to managed PostgreSQL work with TLS required? What JDBC params are needed (`sslmode=require` or `verify-full` with the OVHcloud CA)?
3. Do the Quack nodes' DuckLake Postgres attachments work over TLS with `PGSSLMODE=require` set on the manager environment, and does that env actually reach child nodes in the local runtime?
4. DuckDB httpfs against OVHcloud Object Storage: read and write Parquet with `URL_STYLE vhost` and with `path`, region `gra`. Which one works for DuckLake writes, deletes and `ducklake_cleanup_old_files()`?
5. What is the `max_connections` of the smallest viable PostgreSQL plan, and how many connections does one tenant-db with a 3-node pool hold at steady state? Document the ceiling (known DuckLake constraint: connection exhaustion around 200 attached catalogs).
6. Which entry point (`qod serve` or `qod start`) runs the manager against external Postgres without an embedded Postgres?
7. Remote DuckDB client: does `ATTACH 'quack:qod.<domain>' (TYPE quack, TOKEN ...)` work over TLS on 9494 from a laptop?

### Phase 1: single-server reference deployment

Build all deliverables in section 7 for the local runtime. Deploy our own instance at `qod.<our-domain>` in region `gra` (or the Paris 3-AZ region if Phase 0 shows no blocker). Pass section 9.

### Phase 2: docs and demo

Publish the docs page. Record a 2-minute screen capture of the smoke test flow (connect from DuckDB, RBAC denial, masked column, time travel and undrop). Update the QoD landing page "Which setup do you need?" with an OVHcloud deployment link.

### Phase 3 (separate follow-up, not required for this spec to be done)

- Fleet variant: one manager plus two or more bare metal servers in the same vRack, `QOD_RUNTIME_TYPE=fleet`, join token, `QOD_FLEET_AUTO_APPROVE` restricted to the vRack subnet, manager REST behind HTTPS for joins.
- Terraform (OVH provider) for the managed resources: Public Cloud project resources, managed PostgreSQL, Object Storage buckets and users, vRack attachment.
- OVHcloud KMS (KMIP) for customer-managed keys.

## 9. Acceptance criteria

All must pass on our live instance, and `smoke-test.sh` must cover every automatable one.

Install and lifecycle
- [ ] From a fresh Ubuntu LTS bare metal server and the documented OVHcloud resources, `install.sh` + `preflight.sh` + manager start + `provision-demo.sh` complete with no manual step other than filling `qod.env`.
- [ ] Re-running `install.sh` and `provision-demo.sh` is a no-op (idempotent).
- [ ] `systemctl restart qod-manager` and a full host reboot both bring the service back with all pools serving; no data loss.
- [ ] Killing a Quack node process: the manager respawns it within the reconcile interval.

State placement
- [ ] Control-plane database and one database per tenant-db exist on the managed PostgreSQL; nothing durable on the host besides config and TLS files.
- [ ] All Parquet files are on Object Storage; spill happens on local NVMe.
- [ ] The managed root bucket has versioning off; deleting a tenant-db removes its prefix after the retention window.

Security
- [ ] Only 443, 31338, 9494 (and 22 from admin IPs) answer from the internet. 20900 and node ports do not.
- [ ] `/metrics` is not reachable from the internet.
- [ ] Flight SQL, Quack and UI all present a valid public certificate.
- [ ] Managed PostgreSQL accepts connections only from the vRack subnet, over TLS.
- [ ] `QOD_ACL_ENABLED=true`: user `analyst` is denied writes, sees masked values on the masked column, and only rows allowed by the row policy.
- [ ] New databases are refused unless encrypted (`QOD_REQUIRE_ENCRYPTION=true`).
- [ ] No secret appears in `ps`, journald logs, the repo, or initSql.

Clients
- [ ] ADBC Python client queries over `grpc+tls://qod.<domain>:31338`.
- [ ] JDBC (DBeaver) connects with the documented connection string.
- [ ] DuckDB CLI on a laptop runs `ATTACH 'quack:qod.<domain>' ... (TYPE quack, TOKEN ...)` and joins a local table with a remote governed table.
- [ ] MCP endpoint answers through Caddy with a personal access token; RBAC applies to `run_sql`.

Data features
- [ ] Time travel to a previous snapshot, snapshot tag, undrop of a dropped table, and restore all work on the demo database.
- [ ] Managed maintenance (compaction, cleanup) runs and actually removes old files from Object Storage (watch the known risk that cleanup may silently delete nothing with an external Postgres catalog and explicit data path).

Observability
- [ ] Prometheus scrapes `/metrics` over the vRack or loopback; the shipped "QoD - Single Node" Grafana dashboard shows live data.

Performance sanity
- [ ] `scripts/bench/tpch-load-test/tpch-load-test.py` at 24 workers x 50 iterations completes with zero errors; record throughput and p95 in the docs page with the exact server model.

## 10. Risks and open questions

| Risk | Mitigation |
|---|---|
| Managed PG user lacks `CREATEDB` | Phase 0 Q1. Fallback: pre-create databases, document it; or self-managed Postgres on the bare metal host as a documented alternative. |
| TLS to managed PG not propagated to nodes | Phase 0 Q2 and Q3. Fix in env propagation if needed (open an issue, do not patch the enforcement path). |
| Connection limits on small PG plans | Phase 0 Q5. Document plan sizing; PgBouncer transaction pooling is not assumed to be safe for DuckLake until tested. |
| S3 addressing style mismatch | Phase 0 Q4. Make the style one env var, default to whatever passes. |
| DuckLake cleanup silently a no-op with external catalog | Explicit acceptance check in section 9. |
| Object Storage reached over public endpoint, not vRack | Accept for v1, HTTPS + scoped credentials. Check whether a private endpoint exists for the chosen region. |
| Docs say `qod start`, product moved to `qod serve` | Phase 0 Q6, then align docs. |

## 11. References

- QoD single-server production deployment: https://docs.starlake.ai/qod/next/operating/deploy-single-server
- QoD fleet deployment: https://docs.starlake.ai/qod/next/operating/deploy-fleet
- QoD configuration reference: https://docs.starlake.ai/qod/next/reference/configuration
- QoD local runtime: https://docs.starlake.ai/qod/next/operating/deploy-local
- OVHcloud Object Storage endpoints: https://docs.ovhcloud.com/de/guides/storage-and-backup/object-storage/s3-location
- OVHcloud Public Cloud Databases, getting started: https://docs.ovhcloud.com/de/guides/public-cloud/databases/getting-started
- OVHcloud Public Cloud Databases on vRack: https://docs.ovhcloud.com/es/guides/public-cloud/databases/configure-vrack
- OVHcloud Object Storage SSE-C / SSE-OMK: https://docs.ovhcloud.com/en/guides/storage-and-backup/object-storage/s3-encrypt-your-objects-with-sse-c
- OVHcloud KMS: https://www.ovhcloud.com/en/identity-security-operations/key-management-service/
