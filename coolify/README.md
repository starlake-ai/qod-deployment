# quack-on-demand on Coolify

Deploy the published `starlakeai/quack-on-demand` manager on an existing
[Coolify](https://coolify.io) host as a self-contained Docker Compose
resource: bundled Postgres + bundled SeaweedFS (S3), on Coolify-managed
named volumes. The stack comes up as a **full working demo by default** -
the `acme` (TPC-H) and `globex` (TPC-DS) tenants are seeded at scale
factor 1, so the UI and FlightSQL are immediately queryable.

REST/UI (`:20900`) is plain HTTP and rides Coolify's Traefik with automatic
Let's Encrypt HTTPS. The one non-trivial part is **FlightSQL** (`:31338`),
which is gRPC over HTTP/2 - Coolify's default Traefik does not handle gRPC
out of the box. This guide gives three working approaches for it.

## Why FlightSQL needs special handling

quack-on-demand exposes a multi-tenant Arrow FlightSQL gateway. Flight SQL
is gRPC over HTTP/2, and Coolify's auto-generated proxy labels fight with
the manual configuration gRPC needs. Pick one approach below.

## Decision table

|                                        | B1 - Direct publish         | A - h2c (TLS at Traefik)        | B2 - TCP passthrough            |
|----------------------------------------|-----------------------------|---------------------------------|---------------------------------|
| TLS terminated by                      | QoD (self-signed)           | Traefik (Let's Encrypt)         | QoD                             |
| Traefik in the path                    | No                          | Yes (decrypts, forwards h2c)    | Yes (TCP only, no decrypt)      |
| Coolify proxy static edit              | No                          | No                              | Yes (new `:31338` entrypoint)   |
| Certificate source                     | You provide / self-signed   | Let's Encrypt (auto-renew)      | You provide / self-signed       |
| Multiplex many Flight backends on one port | No                      | No (Host-based on 443)          | Yes (by SNI)                    |
| Client URI                             | `grpc+tls://host:31338`     | `grpc+tls://flight.host:443`    | `grpc+tls://flight.host:31338`  |
| Compose file                           | `compose.b1-direct.yml`     | `compose.a-h2c.yml`             | `compose.b2-tcp-passthrough.yml`|
| Complexity                             | star                        | star star                       | star star star                  |

**Recommendation:** start with **B1**. Move to **A** if you want Traefik to
manage auto-renewed Let's Encrypt certs on a shared 443. Reach for **B2**
only when you genuinely need SNI multiplexing of several Flight backends on
one port.

## Common setup (all approaches)

1. In Coolify, create a new **Docker Compose** resource pointing at this
   repo (or paste the chosen `compose.*.yml`).
2. Copy `.env.example` into the resource's environment (or set the keys as
   Coolify env vars). **Rotate `ADMIN_PASSWORD` and the `QOD_S3_*` keys
   before exposing anything beyond a private host.**
3. Set `QUACK_UI_FQDN` to the domain you want the REST/UI on (or leave it
   blank for a Coolify-generated domain). Coolify provisions HTTPS for it.
4. Deploy. First boot bootstraps the `acme`/`globex` tenants and the two
   one-shot seed services load TPC-H + TPC-DS at `LOAD_TPC` scale (default
   1). The seeders are idempotent - a re-deploy skips already-loaded data.

### Demo seeding knobs

- `QOD_BOOTSTRAP_YAML=classpath:bootstrap-demo.yaml` (default) creates the
  demo tenants + RBAC. Set it empty to boot a clean, tenant-less manager.
- `LOAD_TPC=1` (default) sets the scale factor for **both** benchmarks.
  `LOAD_TPC=0` skips auto-loading data (tenant structure still created).
- `LOAD_TPCH` / `LOAD_TPCDS` override one benchmark; set either to `0` to
  skip just that one.

## Approach B1 - Direct publish (recommended)

Uses `compose.b1-direct.yml`. The manager terminates FlightSQL TLS with a
self-signed cert (auto-generated into the `certs` volume on first boot);
the edge is published straight on the host at `:31338`, bypassing Traefik.

1. Deploy `compose.b1-direct.yml` with `TLS=true` (default).
2. Ensure the Coolify host's firewall allows inbound `:31338`.
3. Connect a Flight client to `grpc+tls://<host>:31338`, skipping cert
   verification (self-signed) or trusting a cert you mounted into `certs`.

To swap in a real certificate, mount your chain + key into the `certs`
volume as `server-cert.pem` / `server-key.pem`.

## Approach A - h2c (TLS at Traefik)

Uses `compose.a-h2c.yml`. The manager serves plaintext h2c; Traefik
terminates Let's Encrypt TLS on the shared `:443` and forwards h2c.

1. Point a DNS record (e.g. `flight.example.com`) at the Coolify host and
   set `FLIGHT_FQDN` to it.
2. Confirm your Coolify Traefik cert resolver is named `letsencrypt` (the
   default). If not, edit the `certresolver` label in `compose.a-h2c.yml`.
3. Deploy. Traefik issues a cert for `FLIGHT_FQDN` on first request.
4. Connect to `grpc+tls://<FLIGHT_FQDN>:443`.

## Approach B2 - TCP passthrough by SNI

Uses `compose.b2-tcp-passthrough.yml` + `traefik/flightsql-entrypoint.yml`.
The manager terminates TLS; Traefik forwards raw TCP by SNI without
decrypting, so several Flight backends can share one port.

1. Add the `flightsql` entrypoint to Coolify's Traefik using
   `traefik/flightsql-entrypoint.yml` (static config or a `--entrypoints`
   command flag), publish `:31338` on the proxy, and restart the proxy.
2. Set `FLIGHT_FQDN` to the SNI hostname (DNS pointing at the host).
3. Deploy `compose.b2-tcp-passthrough.yml` with `TLS=true`.
4. Connect to `grpc+tls://<FLIGHT_FQDN>:31338`.

## FlightSQL smoke test

After deploying, verify both the proxy path and the seeded demo data. This
uses Python with the ADBC FlightSQL driver:

```bash
pip install adbc-driver-flightsql pyarrow
```

```python
import os
from adbc_driver_flightsql import dbapi, DatabaseOptions

# B1/B2: grpc+tls://<host>:31338   |   A: grpc+tls://<FLIGHT_FQDN>:443
URI = os.environ["FLIGHT_URI"]
conn = dbapi.connect(
    URI,
    db_kwargs={
        "username": "admin",
        "password": os.environ.get("ADMIN_PASSWORD", "admin"),
        # self-signed (B1/B2): skip server cert verification
        DatabaseOptions.TLS_SKIP_VERIFY.value: "true",
    },
)
cur = conn.cursor()
cur.execute("SELECT count(*) FROM acme_tpch.tpch1.lineitem")
print("TPC-H lineitem rows:", cur.fetchone()[0])        # ~6,001,215 at SF=1
cur.execute("SELECT count(*) FROM globex_tpcds.tpcds1.store_sales")
print("TPC-DS store_sales rows:", cur.fetchone()[0])    # ~2,880,404 at SF=1
```

A non-zero count on both confirms the proxy path AND the auto-loaded data.

## Verification before a live deploy (offline)

Run these from the repo root:

```bash
docker compose -f coolify/compose.b1-direct.yml --env-file coolify/.env.example config -q
FLIGHT_FQDN=flight.example.com docker compose -f coolify/compose.a-h2c.yml --env-file coolify/.env.example config -q
FLIGHT_FQDN=flight.example.com docker compose -f coolify/compose.b2-tcp-passthrough.yml --env-file coolify/.env.example config -q
```

All three should exit 0. A live deploy onto a Coolify host (real DNS +
Let's Encrypt) is an operator action and is not covered by these checks.

## Notes and limits

- State lives on named volumes (`pgdata`, `seaweedfs`, `seaweedfs_config`,
  `ducklake`, `certs`). Back these up; deleting them wipes the catalog and
  data.
- In-cluster S3 traffic to SeaweedFS is plaintext (`QOD_S3_USE_SSL=false`)
  and never leaves the compose network.
- TPC-DS structure is always created; its data loads by default too. Set
  `LOAD_TPCDS=0` to skip just the TPC-DS data.
- Single manager process (no HA/autoscaling). Observability profile,
  external managed Postgres/S3, and OIDC are out of scope for this guide.
