# quack-on-demand on Coolify

Deploy the published `starlakeai/quack-on-demand` manager on an existing
[Coolify](https://coolify.io) host as a self-contained Docker Compose
resource: bundled Postgres for the catalog, tenant parquet on a disk-backed
volume (optionally on bundled SeaweedFS S3 - see "Storage backend"). The
stack comes up as a **working minimal demo by default** - one tenant `acme`
seeded with TPC-H at scale factor 1, so the UI and FlightSQL are immediately
queryable. The full two-tenant demo (acme + globex, federation) is one env
var away.

REST/UI (`:20900`) is plain HTTP and rides Coolify's Traefik with automatic
Let's Encrypt HTTPS. The one non-trivial part is **FlightSQL** (`:31338`),
which is gRPC over HTTP/2 - Coolify's default Traefik does not handle gRPC
out of the box. This guide gives three working approaches for it.

## Why FlightSQL needs special handling

quack-on-demand exposes a multi-tenant Arrow FlightSQL gateway. Flight SQL
is gRPC over HTTP/2, and Coolify's auto-generated proxy labels fight with
the manual configuration gRPC needs. Pick one approach below.

## Decision table

|                                        | Direct                      | Offload (h2c at Traefik)        | Passthrough (TCP by SNI)        |
|----------------------------------------|-----------------------------|---------------------------------|---------------------------------|
| TLS terminated by                      | QoD (self-signed)           | Traefik (Let's Encrypt)         | QoD                             |
| Traefik in the path                    | No                          | Yes (decrypts, forwards h2c)    | Yes (TCP only, no decrypt)      |
| Coolify proxy static edit              | No                          | No                              | Yes (new `:31338` entrypoint)   |
| Certificate source                     | You provide / self-signed   | Let's Encrypt (auto-renew)      | You provide / self-signed       |
| Multiplex many Flight backends on one port | No                      | No (Host-based on 443)          | Yes (by SNI)                    |
| Client URI                             | `grpc+tls://host:31338`     | `grpc+tls://flight.host:443`    | `grpc+tls://flight.host:31338`  |
| Compose file                           | `compose.direct.yml`        | `compose.offload.yml`           | `compose.passthrough.yml`       |
| Complexity                             | star                        | star star                       | star star star                  |

**Recommendation:** start with **Direct**. Move to **Offload** if you want
Traefik to manage auto-renewed Let's Encrypt certs on a shared 443. Reach for
**Passthrough** only when you genuinely need SNI multiplexing of several
Flight backends on one port.

## Before you start

You need:
- a running Coolify host;
- this repo connected to Coolify as a Git source (Coolify will clone it);
- a terminal with `openssl` (secret generation) and `python3` (smoke test);
- DNS A records pointing at the Coolify host only for the custom domains you
  choose to set: `QUACK_UI_FQDN` is optional (blank gets a Coolify-generated
  HTTPS domain for the UI), while `FLIGHT_FQDN` is required for Offload and
  Passthrough.

**Secrets are optional but strongly recommended.** Every credential has a
working default baked into the compose file (`admin`/`admin`, `azizam`,
`quackquack`), so the stack boots and runs the full demo with no env vars set.
Those defaults are public and weak, so for anything reachable beyond a trusted
network, generate strong secrets and paste them into Coolify's Environment
Variables. For a quick private trial you can skip this and use the defaults.

```bash
# Run locally; copy each line into Coolify > your resource > Environment Variables
printf 'PG_PASSWORD=%s\n'              "$(openssl rand -base64 24)"
printf 'ADMIN_PASSWORD=%s\n'           "$(openssl rand -base64 24)"
printf 'QOD_S3_SECRET_ACCESS_KEY=%s\n' "$(openssl rand -base64 24)"   # only used with COMPOSE_PROFILES=seaweedfs
printf 'API_KEY=%s\n'                  "$(openssl rand -hex 32)"
```

Then pick ONE approach below and follow it top to bottom. (If you skipped the
secrets, just omit them from the Environment Variables in each approach.)

### Demo seeding knobs (apply to every approach)

Add any of these to Environment Variables to change the default minimal demo:

- `QOD_BOOTSTRAP_YAML=classpath:bootstrap-demo-minimal.yaml` (default) creates
  one tenant (`acme`), one pool (`bi`), one dual node - the single-database
  shape. Needs image 0.3.7+. For the full two-tenant demo (acme + globex,
  three pools, federation) set it to `classpath:bootstrap-demo.yaml` and pair
  it with `LOAD_TPCDS=1`. Set it empty to boot a clean, tenant-less manager.
- `LOAD_TPCH=1` (default) seeds TPC-H at that scale factor into `acme`;
  `LOAD_TPCDS=0` (default) skips TPC-DS data (the minimal manifest has no
  `globex` tenant to serve it).
- `LOAD_TPC=N` is the legacy single knob for both benchmarks; the
  per-benchmark vars above override it.

### Storage backend (apply to every approach)

By default tenant parquet lands on the disk-backed `ducklake` volume - no
extra services. Knobs (all in `.env.example`):

- `DUCKLAKE_VOLUME=ducklake` (default) keeps a Coolify-managed named volume.
  Set an absolute host path instead (e.g. `/mnt/data/ducklake`, a mounted
  disk on the Coolify server) to bind-mount that disk into the stack.
- To use the bundled SeaweedFS S3 instead of a disk, set both:
  ```
  COMPOSE_PROFILES=seaweedfs
  DUCKLAKE_ROOT=s3://ducklake
  ```
  (`s3://<S3_BUCKET>` if you changed the bucket name.)

Pick the backend before the first deploy: DuckLake stores absolute data
paths in the catalog, so switching later requires wiping the Postgres and
data volumes and re-seeding.

## Option 1: Direct (start here)

The manager terminates FlightSQL TLS (self-signed) and the edge is published
straight on the host at `:31338`. No Traefik in the FlightSQL path; the
REST/UI still gets Coolify's managed HTTPS.

1. **(Coolify UI)** New Resource -> **Docker Compose** -> connect this repo ->
   set **Docker Compose Location** to `/coolify/compose.direct.yml`.
2. **(Coolify UI)** Environment Variables -> paste the four secrets from
   "Before you start", then add:
   ```
   QUACK_UI_FQDN=qod.example.com    # optional; leave blank for a Coolify-generated HTTPS domain
   TLS=true
   ```
3. Open inbound `31338/tcp` on the **server where this resource runs** - the
   same machine you will use as `<host>` below. In a single-server Coolify
   install that is the Coolify server itself; with remote destination servers
   it is whichever one you deployed onto. Open it in BOTH the host OS firewall
   and any cloud network firewall / security group in front of the VM. On that
   server:
   ```bash
   sudo ufw allow 31338/tcp        # host firewall; ALSO open :31338 in your cloud security group
   ```
4. **(Coolify UI)** Click **Deploy**. First boot bootstraps the `acme`
   tenant and loads TPC-H (SF=1); the seeders are idempotent, so a
   re-deploy skips already-loaded data.
5. Point your browser at the admin UI: `https://<QUACK_UI_FQDN>` (or the domain
   Coolify generated for the resource, shown on its page). Log in with username
   `admin` (from `ADMIN_USERNAME`) and your `ADMIN_PASSWORD` (default `admin`).
   You should see the seeded `acme` tenant.
6. Smoke test - set these, then run the script under "FlightSQL smoke test":
   ```bash
   export FLIGHT_URI="grpc+tls://<host>:31338"   # <host> = public IP/DNS of the server this resource runs on
   export ADMIN_PASSWORD="<the ADMIN_PASSWORD you generated>"
   ```

Optional: to serve a real (non-self-signed) cert, mount your chain + key into
the `certs` volume as `server-cert.pem` / `server-key.pem`.

## Option 2: Offload (h2c, TLS at Traefik)

The manager serves plaintext h2c; Coolify's Traefik terminates a Let's Encrypt
cert on the shared `:443` and forwards h2c. Auto-renewed certs, no host port to
open.

1. Confirm your FlightSQL DNS record resolves to the Coolify host:
   ```bash
   dig +short flight.example.com   # must print the Coolify host's public IP
   ```
2. **(Coolify UI)** New Resource -> **Docker Compose** -> connect this repo ->
   set **Docker Compose Location** to `/coolify/compose.offload.yml`.
3. **(Coolify UI)** Environment Variables -> paste the four secrets from
   "Before you start", then add (the `TLS` knob is unused here - the compose
   pins the manager to h2c):
   ```
   QUACK_UI_FQDN=qod.example.com    # optional; leave blank for a Coolify-generated HTTPS domain
   FLIGHT_FQDN=flight.example.com   # REQUIRED; a blank value yields an invalid Traefik rule
   ```
4. **(Coolify UI)** Confirm your Traefik cert resolver is named `letsencrypt`
   (Coolify's default). If it differs, edit the `certresolver` label in
   `compose.offload.yml`.
5. **(Coolify UI)** Click **Deploy**. Traefik issues the cert for `FLIGHT_FQDN`
   on the first request.
6. Point your browser at the admin UI: `https://<QUACK_UI_FQDN>` (or the domain
   Coolify generated for the resource, shown on its page). Log in with username
   `admin` (from `ADMIN_USERNAME`) and your `ADMIN_PASSWORD` (default `admin`).
   You should see the seeded `acme` tenant.
7. Smoke test - set these, then run the script under "FlightSQL smoke test":
   ```bash
   export FLIGHT_URI="grpc+tls://flight.example.com:443"
   export ADMIN_PASSWORD="<the ADMIN_PASSWORD you generated>"
   ```

## Option 3: Passthrough (TCP by SNI)

The manager terminates TLS; Traefik forwards raw TCP by SNI without decrypting,
so several Flight backends can share one port. This is the only approach that
needs a one-time edit to Coolify's proxy.

1. Confirm your FlightSQL DNS record resolves to the Coolify host:
   ```bash
   dig +short flight.example.com   # must print the Coolify host's public IP
   ```
2. Add a dedicated `flightsql` TCP entrypoint to Coolify's Traefik, then
   restart the proxy. Using `coolify/traefik/flightsql-entrypoint.yml` as the
   reference, in the Coolify UI go to **Server -> Proxy -> Configuration** and
   add `--entrypoints.flightsql.address=:31338` to the `coolify-proxy` command
   plus a `31338:31338` port publish. Then, on the Coolify host:
   ```bash
   docker restart coolify-proxy
   ss -tln | grep -q ':31338' && echo "proxy entrypoint listening on :31338"
   ```
3. **(Coolify UI)** New Resource -> **Docker Compose** -> connect this repo ->
   set **Docker Compose Location** to `/coolify/compose.passthrough.yml`.
4. **(Coolify UI)** Environment Variables -> paste the four secrets from
   "Before you start", then add:
   ```
   QUACK_UI_FQDN=qod.example.com    # optional; leave blank for a Coolify-generated HTTPS domain
   FLIGHT_FQDN=flight.example.com   # REQUIRED; SNI hostname Traefik matches on
   TLS=true
   ```
5. **(Coolify UI)** Click **Deploy**.
6. Point your browser at the admin UI: `https://<QUACK_UI_FQDN>` (or the domain
   Coolify generated for the resource, shown on its page). Log in with username
   `admin` (from `ADMIN_USERNAME`) and your `ADMIN_PASSWORD` (default `admin`).
   You should see the seeded `acme` tenant.
7. Smoke test - set these, then run the script under "FlightSQL smoke test":
   ```bash
   export FLIGHT_URI="grpc+tls://flight.example.com:31338"
   export ADMIN_PASSWORD="<the ADMIN_PASSWORD you generated>"
   ```

## FlightSQL smoke test

After deploying, verify both the proxy path and the seeded demo data. This
uses Python with the ADBC FlightSQL driver. The edge authenticates every
connection from gRPC call headers: `tenant` + `pool` scope it to one
tenant's pool, and `superuser: true` lets the system `admin` user
authenticate against the global realm while targeting that pool.

```bash
pip install adbc-driver-flightsql pyarrow
```

```python
import os
from adbc_driver_flightsql import dbapi, DatabaseOptions

# Direct/Passthrough: grpc+tls://<host>:31338   |   Offload: grpc+tls://<FLIGHT_FQDN>:443
URI = os.environ["FLIGHT_URI"]
hdr = DatabaseOptions.RPC_CALL_HEADER_PREFIX.value
conn = dbapi.connect(
    URI,
    db_kwargs={
        "username": "admin",
        "password": os.environ.get("ADMIN_PASSWORD", "admin"),
        hdr + "tenant": "acme",
        hdr + "pool": "bi",
        hdr + "superuser": "true",
        # self-signed (Direct/Passthrough): skip server cert verification
        DatabaseOptions.TLS_SKIP_VERIFY.value: "true",
    },
    autocommit=True,
)
cur = conn.cursor()
cur.execute("SELECT count(*) FROM acme_tpch.tpch1.lineitem")
print("TPC-H lineitem rows:", cur.fetchone()[0])        # ~6,001,215 at SF=1
conn.close()
```

A non-zero count confirms the proxy path AND the auto-loaded data. With the
full demo (`classpath:bootstrap-demo.yaml` + `LOAD_TPCDS=1`), repeat with a
second connection scoped to `tenant: globex` / `pool: bi` and query
`globex_tpcds.tpcds1.store_sales` (~2,880,404 rows at SF=1) - a connection
only sees the catalogs of the tenant-db behind its pool.

## Verification before a live deploy (offline)

Run these from the repo root:

```bash
docker compose -f coolify/compose.direct.yml --env-file coolify/.env.example config -q
FLIGHT_FQDN=flight.example.com docker compose -f coolify/compose.offload.yml --env-file coolify/.env.example config -q
FLIGHT_FQDN=flight.example.com docker compose -f coolify/compose.passthrough.yml --env-file coolify/.env.example config -q
```

All three should exit 0. A live deploy onto a Coolify host (real DNS +
Let's Encrypt) is an operator action and is not covered by these checks.

## Notes and limits

- State lives on named volumes: `pgdata`, `ducklake` (or your
  `DUCKLAKE_VOLUME` host path), `certs`, plus `seaweedfs` +
  `seaweedfs_config` when the seaweedfs profile is on. Back these up;
  deleting them wipes the catalog and data.
- With `COMPOSE_PROFILES=seaweedfs`, in-cluster S3 traffic to SeaweedFS is
  plaintext (`QOD_S3_USE_SSL=false`) and never leaves the compose network.
- The `tpcds-seed` container always runs; at `LOAD_TPCDS=0` (the minimal
  default) it only creates the empty `globex_tpcds` structure, which the
  minimal manifest leaves unserved.
- Single manager process (no HA/autoscaling). Observability profile,
  external managed Postgres/S3, and OIDC are out of scope for this guide.
