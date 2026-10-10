# QoD on OVHcloud bare metal (reference deployment)

Native install of Quack on Demand on one OVHcloud bare metal server: managed
PostgreSQL over vRack for the control plane and DuckLake catalogs, Object
Storage for parquet, Caddy for public TLS. Full guide:
https://docs.starlake.ai/qod/operating/deploy-ovhcloud

Spec: [`../qod-ovhcloud-deployment-spec.md`](../qod-ovhcloud-deployment-spec.md).
Phase 0 evidence: [`PHASE0.md`](PHASE0.md). Backup and restore: [`backup.md`](backup.md).

## Run order (on the server, as root)

    sudo git clone https://github.com/starlake-ai/qod-deployment /opt/qod-deploy-src
    cd /opt/qod-deploy-src/ovhcloud/baremetal
    sudo ./install.sh                 # first run installs /etc/qod/qod.env and stops: fill it
    sudo ./install.sh                 # second run does the work
    sudo /opt/qod-deploy/preflight.sh
    sudo systemctl start qod-manager
    sudo /opt/qod-deploy/provision-demo.sh
    sudo ./observability/install-observability.sh    # optional, loopback only

`install.sh` is idempotent and ends with `install.sh: done, changed: N`.
`preflight.sh` also checks that the `postgres` maintenance database exists: QoD
0.9.11 creates every tenant-db database from it (hardcoded), while OVHcloud
managed PostgreSQL only ships `defaultdb`. If it fails, run
`CREATE DATABASE postgres;` once as `avnadmin`.
It refuses to apply the firewall if an authenticated SSH session comes from an
address outside `QOD_DEPLOY_ADMIN_CIDRS`, and refuses a vRack NIC
(`QOD_DEPLOY_VRACK_IFACE`) that does not exist or carries the default route.
Grafana is reached through `ssh -L 3000:127.0.0.1:3000 <host>`.

## Smoke test (from your workstation)

From your checkout of this repository, in `ovhcloud/baremetal`. The ssh user needs
passwordless sudo on the host: the checks run `ssh -o BatchMode=yes ... sudo ...`,
so a sudo password prompt fails them.

    cd ovhcloud/baremetal
    QOD_SMOKE_HOST=ubuntu@qod.<domain> QOD_SMOKE_DOMAIN=qod.<domain> ./smoke-test.sh
    ./smoke-test.sh --only S2b,D2        # IDs as printed (prefix match: X4 runs X4a and X4b)
    ./smoke-test.sh --skip-disruptive    # skips L2, L3a, L3b, L4

Optional variables:

| Variable | Effect |
|---|---|
| `QOD_SMOKE_NO_IPV6=1` | Do not fail X1 when the domain has an AAAA record but this workstation has no IPv6 |
| `QOD_SMOKE_PG_PUBLIC_HOST` | Extra public hostname of the managed PG for X4b to probe |
| `QOD_SMOKE_OPENSSL` | Path to an OpenSSL 1.1.1+/3 binary for X3 |
| `NODE_PROCESS` | Node process name for L4 (default `duckdb`; see PHASE0.md Q3) |

Workstation prerequisites: ssh access with passwordless sudo on the host, OpenSSL 1.1.1+ or 3
(not LibreSSL: on macOS `brew install openssl@3`), java 17+, the `duckdb` CLI,
`uv`/`uvx`, `jq`, `nc`, `dig`, `curl`.

Exit code is the number of FAILs (capped at 125). SKIP is not counted: it means
the check cannot be verified here, and prints why.

## Manual checks the smoke test cannot do

- Port 22 is closed from a non-admin IP (try from a network outside `QOD_DEPLOY_ADMIN_CIDRS`).
- X4b: in the OVHcloud console, the managed PG authorised IPs equal the vRack subnet only. The smoke test SKIPs with this instruction when the PG host resolves to private addresses only.
- DBeaver connects with the documented Flight SQL settings.
- DuckDB client attaches over `quack:` with certificate verification (PHASE0.md Q7).
- A real spill to NVMe under memory pressure (S2b only checks the effective `temp_directory`).
- D2 may SKIP until files become eligible for cleanup: v0.9.11 enforces a 1 day minimum for retention, grace and orphan age. The SKIP prints the earliest UTC time; re-run `--only D2` after it.

## Troubleshooting

### TPC-H load fails

`provision-demo.sh` generates TPC-H SF1 parquet on the host, stages it under
`s3://<QOD_MANAGED_STORE_BUCKET>/qod-staging/tpch/` and loads it with
`CREATE TABLE ... AS SELECT * FROM read_parquet('s3://...')` through the edge
(nodes cannot read host files). The staging prefix is removed whether the load
succeeds or not. An S3 403 on `qod-staging/` means the node's S3 secret for the
managed-storage database does not cover that prefix. Fallbacks, in this order:

1. Stage under the database's own managed prefix: read `dataPath` from
   `qod --json database list --tenant demo` and set `STAGING_PREFIX` in
   `provision-demo.sh` to that prefix followed by `qod-staging/tpch`.
2. Generate the tables locally with DuckDB, `ATTACH 'quack:<domain>'` as the admin and
   `INSERT INTO qod.tpch1.<table> SELECT * FROM <local table>` table by table.

Record the path that worked as `TPCH_LOAD_PATH` in `PHASE0.md`, then re-run
`sudo /opt/qod-deploy/provision-demo.sh` (idempotent).

## Upgrading QoD

Every version is pinned; nothing resolves "latest".

| Pin | File | What it pins |
|---|---|---|
| `QOD_PIN` | `install.sh` | qod CLI on the host and `QOD_VERSION` in the qod-manager drop-in (the manager jar `qod start` runs) |
| `QOD_TAG` | `observability/install-observability.sh` | Grafana dashboard tag, stamped in `/var/lib/grafana/dashboards/.qod-dashboard-tag` |
| `LOADTEST_QOD_VERSION`, `LOADTEST_SHA256` | `smoke/perf.sh` | P1 load tester URL and checksum |
| `QOD_PIN` (fallback) | `smoke/lib.sh` | qod CLI of the smoke test, only when it cannot read the host's `QOD_VERSION` |
| `QOD_PIN` | `phase0/spike.sh` | transient manager of the Phase 0 spike |
| `UV_PIN` | `install.sh` | uv |
| `DUCKDB_PY_PIN` | `provision-demo.sh`, `phase0/spike.sh` | duckdb used on the host (TPC-H parquet, Phase 0) |
| `AWSCLI_PIN` | `lib/common.sh` | AWS CLI for Object Storage |
| `ADBC_VERSION`, `PYARROW_VERSION`, `JDBC_DRIVER_VERSION`, `JDBC_DRIVER_SHA256` | `smoke/clients.sh` | smoke client drivers |

To move to release `X.Y.Z`:

1. Read the release notes and compare `qod.env.example` with them. The `v0.9.11`
   file:line comments in `preflight.sh` and `smoke/` record facts checked against that
   tag: re-check the ones the release touches.
2. In this repo: set `QOD_PIN="X.Y.Z"` in `install.sh`, `phase0/spike.sh` and the
   `smoke/lib.sh` fallback, `QOD_TAG="vX.Y.Z"` in `observability/install-observability.sh`,
   and in `smoke/perf.sh` `LOADTEST_QOD_VERSION="X.Y.Z"` with `LOADTEST_SHA256` from
   `curl -fsSL https://raw.githubusercontent.com/starlake-ai/quack-on-demand/vX.Y.Z/scripts/bench/tpch-load-test/tpch-load-test.py | shasum -a 256`.
   The tests that assert the pins (`test/install-idempotency.sh`, `test/unit/render.bats`,
   `smoke-lib.bats`, `smoke-obs-perf.bats`, `observability.bats`) fail until you update
   them too: that is on purpose. Run `./test/run.sh all`, commit.
3. On the server, in the checkout: `sudo git pull`, `sudo ./install.sh` (installs the
   qod CLI and rewrites the version drop-in), `sudo systemctl restart qod-manager`
   (install.sh prints the reminder), then `sudo ./observability/install-observability.sh`
   if you use it (the tag stamp differs, so it downloads the new dashboard).
4. From the workstation: `./smoke-test.sh`. It runs the qod CLI release the host runs;
   P1 FAILs if `smoke/perf.sh` still pins another load tester release.

Other operating notes:

- Demo and Grafana passwords (`QOD_DEMO_*_PASSWORD`, `QOD_DEPLOY_GRAFANA_ADMIN_PASSWORD`)
  need 12+ characters. `validate_env` also gates `preflight.sh --boot`
  (qod-manager `ExecStartPre`), so a shorter value refuses to start the manager.
- `/etc/nftables.conf` and `/etc/caddy/Caddyfile` are managed by dpkg packages and
  overwritten by this deployment. Unattended upgrades may prompt about them: configure
  `Dpkg::Options::=--force-confold` (for example in `/etc/apt/apt.conf.d/`) to keep ours.

## Offline tests (on a workstation)

    ./test/run.sh unit|static|idempotency|all

Needs shellcheck and Docker. `unit` runs shellcheck, then `test/bash32.sh`
(smoke trap paths under bash 3.2, relevant on macOS), then the bats suite in
a container. `static` validates Caddy, nftables and systemd files;
`idempotency` runs `install.sh` twice in `ubuntu:24.04`.

## Files

| File | Purpose |
|---|---|
| `qod.env.example` | All settings (spec section 5) plus deployment keys |
| `install.sh` | Idempotent host bootstrap; pins the deployed QoD release (`QOD_PIN`) |
| `preflight.sh` | Checks before first boot; `--boot` runs as ExecStartPre |
| `provision-demo.sh` | Demo tenant, encrypted DuckLake database, pool, TPC-H SF1, roles and users |
| `provision/` | RBAC and TPC-H SQL templates, host-side parquet generator |
| `lib/` | `common.sh`, `env.sh` (validate_env), `sizing.sh`, `render.sh` |
| `systemd/` | `qod-manager.service`, `qod-cert-sync.service` and `.timer` (the `.path` unit is rendered by install.sh) |
| `Caddyfile`, `caddy-cert-hook.sh` | Public TLS on 443, certificate copy for 31338 and 9494 |
| `firewall.nft` | nftables ruleset (spec section 6) |
| `observability/` | `install-observability.sh`, loopback Prometheus and Grafana configs |
| `smoke-test.sh`, `smoke/` | Automated acceptance checks (spec section 9) |
| `phase0/spike.sh`, `PHASE0.md` | Phase 0 evidence collection and decisions |
| `backup.md` | Backup and restore |
| `test/` | Offline tests: shellcheck, bats (`unit/`), `static.sh`, `install-idempotency.sh`, `bash32.sh` |
