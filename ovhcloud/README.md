# quack-on-demand on OVHcloud: single-node reference deployment

This is the sovereign-cloud native reference deployment of
quack-on-demand (QoD): a Terraform stack that provisions a durable, secured
QoD gateway on OVHcloud Public Cloud, with no Docker and no Kubernetes,
in a single `terraform apply`.

The primary audience for this artifact is a cloud-provider partnership
conversation (OVHcloud today, a second sovereign cloud later): a working
reference architecture is the deliverable that makes such a partnership
concrete. End users who want to run QoD durably in their own OVHcloud
account are the secondary audience, and this same stack is what they use.

The full requirements this deployment is built against are in
[`specs/ovh-specs.md`](specs/ovh-specs.md).

## Architecture

```
                               Internet
                                  |
             allowed CIDRs --+-- operator_cidr (SSH only)
                                 |               |
                                 v               v
+------------------------------------------------------------+
| OVHcloud Public Cloud                                      |
|                                                            |
|  +------------------------------------------------------+  |
|  | manager VM (Ext-Net)                                 |  |
|  |                                                      |  |
|  | FlightSQL :31338 (TLS) -- public, allowed CIDRs      |  |
|  | REST      :20900       -- localhost, SSH tunnel      |  |
|  |                                                      |  |
|  | quack-on-demand.service (systemd)                    |  |
|  | scratch: local NVMe (DuckDB spill + caches)          |  |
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

The manager VM holds no durable state: DuckLake's catalog lives in the
managed PostgreSQL instance (reachable only over the private network, never
by public IP) and DuckLake's data lives in the S3 bucket. Local NVMe on the
VM is scratch only, regenerable on any rebuild.

## Documentation

| Doc | Covers |
| --- | --- |
| [`docs/quickstart.md`](docs/quickstart.md) | Prerequisites, the one manual credential step, `terraform apply`, connecting a client and running a query (DR-1). |
| [`docs/hardening.md`](docs/hardening.md) | Every security requirement (SR-1 through SR-6): the mechanism, and how to verify it on a live deployment. |
| [`docs/operations.md`](docs/operations.md) | What the customer owns versus what Starlake never has access to, the no-HA limitation and rebuild procedure, upgrades, and destroy/apply semantics (DR-2, DR-3). |
| [`docs/costs.md`](docs/costs.md) | A worked monthly cost example at default sizing, contrasted with the equivalent hyperscaler line items (DR-4). |
| [`docs/porting.md`](docs/porting.md) | What changes, module by module, to run this on a second sovereign cloud (DR-5, FR-9). |
| [`docs/spec-deviations.md`](docs/spec-deviations.md) | Where the implementation departs from the literal spec text, and how each open question (OQ-1 through OQ-5) was resolved. |
| [`specs/ovh-specs.md`](specs/ovh-specs.md) | The full requirements spec this deployment is built against. |
| [`test/smoke.sh`](test/smoke.sh) | The end-to-end acceptance test, one function per acceptance criterion (AC-1 through AC-8). |
| [`test/render-check.sh`](test/render-check.sh) | Renders `templates/cloud-init.sh.tftpl` for both `tls_mode` values and checks the result: valid bash, shellcheck-clean, no unrendered template-escape leftovers, and a hostile-character admin password carried byte-literally into the env file. |

## Status

Static verification is complete: `terraform validate` and `terraform test`
pass against mock providers for the root stack and all five modules,
`shellcheck` is clean on `cloud-init.sh.tftpl` and `test/smoke.sh`, and
[`test/render-check.sh`](test/render-check.sh) renders the cloud-init
template for both TLS modes and verifies the output is syntactically valid,
shellcheck-clean, and carries injected secrets byte-literally, so
template-render coverage is a script you can run yourself, not an unverified
claim. All eight acceptance criteria from the spec are encoded as functions
in `test/smoke.sh`
(`ac1` through `ac8`), but a real-account `terraform apply` against
OVHcloud has not yet been run. Until that first apply happens, AC-1's
under-30-minutes figure is unproven, as is anything else in the acceptance
criteria that only a live OVH Managed PostgreSQL cluster, a live S3 bucket,
and a live VM can actually demonstrate. Treat this stack as ready for a
first real apply and smoke-test run, not as a validated production
deployment yet.
