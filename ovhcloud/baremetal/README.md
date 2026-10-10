# QoD on OVHcloud bare metal (reference deployment)

Native install of Quack on Demand on one OVHcloud bare metal server: managed
PostgreSQL over vRack for the control plane and DuckLake catalogs, Object
Storage for parquet, Caddy for public TLS. Full guide:
https://docs.starlake.ai/qod/operating/deploy-ovhcloud

Spec: [`../qod-ovhcloud-deployment-spec.md`](../qod-ovhcloud-deployment-spec.md).
Phase 0 evidence: [`PHASE0.md`](PHASE0.md). Backup and restore: [`backup.md`](backup.md).

## Run order (on the server, as root)

    git clone https://github.com/starlake-ai/qod-deployment /opt/qod-deploy-src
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

Workstation prerequisites: ssh access with sudo on the host, OpenSSL 1.1.1+ or 3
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

## Upgrading QoD

- `QOD_PIN` in `install.sh` is the only pin. Edit that one line, re-run `sudo ./install.sh`,
  then `sudo systemctl restart qod-manager` (install.sh prints the reminder).
  Also bump `QOD_TAG` in `observability/install-observability.sh` if the dashboard changed.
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
| `install.sh` | Idempotent host bootstrap; pins the QoD release (`QOD_PIN`) |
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
