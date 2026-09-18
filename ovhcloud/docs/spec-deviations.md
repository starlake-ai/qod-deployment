# Spec deviations and open-question resolutions

This records where the implementation departs from the literal text of
[`specs/ovh-specs.md`](../specs/ovh-specs.md), and how each open question
(OQ-1 through OQ-5) was resolved. Nothing here was dropped silently; each
item was a deliberate call made during implementation, verified against the
code below rather than restated from the plan.

## Deviations

### 1. FR-11 (QoD install method): met literally, not deviated

An earlier planning draft assumed QoD's assembly jar was only reachable
through a `git clone` of the app repo plus its `scripts/run-jar.sh`
launcher, since Maven Central publication stopped at release 0.4.0. That
assumption predates this implementation and turned out to be unnecessary.
The actual install in
[`terraform/templates/cloud-init.sh.tftpl`](../terraform/templates/cloud-init.sh.tftpl)
is exactly what FR-11 specifies:

```
sudo -Hu "${QOD_USER}" /usr/local/bin/uv tool install "qod==${qod_version}"
```

There is no git clone and no `run-jar.sh` anywhere in this stack. The `qod`
PyPI package and the manager assembly jar are released in lockstep: `qod
start` (the systemd `ExecStart` command) downloads the pinned assembly jar
from the matching GitHub release and verifies it against the release's
published `.sha256` before running it. `qod_version` is a pinned Terraform
variable (default `0.9.2`, validated to reject unpinned values such as
`latest`) in `terraform/variables.tf`, so FR-11's "no unpinned installs"
holds as written.

This resolves **OQ-2** (Java runtime: bundled or system prerequisite) as a
system prerequisite: `qod` is a Scala 3 / JVM artifact and does not bundle a
runtime. Cloud-init installs `openjdk-21-jre-headless` from the Ubuntu
archive before the `uv tool install` step, satisfying FR-10's requirement
that the JRE dependency not be discovered by the user at first start.

### 2. FR-4 (database port): derived, not a defaulted input

FR-4 asks for the database port to be "a module input with the provider's
actual default." OVH Managed PostgreSQL allocates a per-cluster port in the
20000s that is only known after the cluster is created; there is no fixed
provider default to hardcode as an input's default value. The implementation
in [`terraform/modules/postgres/outputs.tf`](../terraform/modules/postgres/outputs.tf)
reads the port from the cluster's own endpoint attributes:

```
output "port" {
  value = var.port_override != 0 ? var.port_override : local.pg_endpoint.port
}
```

`db_port_override` (`terraform/variables.tf`, default `0`) is the escape
hatch if OVH's API ever fails to expose the port, but the default path
derives it. This is strictly safer than a defaulted input, since nothing in
this stack ever hardcodes `5432`, which is FR-4's underlying intent.

### 3. FR-14 (TLS on the catalog connection): enforced server-side, not asserted by the smoke test

FR-14 asks for the config template to set the catalog connection with "TLS
required." QoD builds its DuckLake catalog JDBC URLs as
`jdbc:postgresql://host:port/db` with no `sslmode` parameter across roughly
fifteen call sites in the app, so there is no client-side flag this
deployment's config template can set to pin TLS. What actually enforces TLS
is the server side: OVH Managed PostgreSQL refuses cleartext connections
outright. Against a server that refuses cleartext, pgjdbc's default
`sslmode=prefer` and libpq's default (used by DuckDB's Postgres scanner in
spawned query nodes) both negotiate TLS, so every real connection this
deployment makes is encrypted even though no client configuration says so
explicitly.

Unlike an earlier plan draft claimed, `test/smoke.sh` does not attempt an
`sslmode=disable` connection and assert its refusal; that check does not
exist in the current smoke test. AC-6 in `test/smoke.sh` (`ac6`) only proves
the database is unreachable from the public internet, which is a related
but distinct guarantee (FR-2, not FR-14). A manual verification of TLS
enforcement from the manager VM, which has private-network access to the
cluster, is:

```bash
psql "host=<pg_host> port=<pg_port> dbname=qod sslmode=disable"
```

This is expected to fail with a TLS-related refusal from the server. Adding
this as an automated check to `test/smoke.sh` is a reasonable follow-up, not
yet done.

### 4. AC-3 (destroy/apply preserves data): read as "the node holds no durable state"

AC-3's literal text ("`terraform destroy` then `terraform apply` yields a
working gateway with the original data intact") cannot hold for a full
destroy: destroying the stack also destroys the S3 bucket and the database
cluster, which is exactly what FR-7 ("no orphaned resources") demands. The
only reading under which AC-3 and FR-7 are both satisfiable is that the
*compute node* holds no durable state, so replacing it (not destroying the
whole stack) is a no-op for data.

This is what is implemented and tested. `test/smoke.sh`'s `ac3` function
runs `terraform apply -replace=module.instance.openstack_compute_instance_v2.qod`,
which destroys and recreates only the VM, then re-verifies the row count
inserted by `ac2` survives. The database module additionally sets
`deletion_protection` (`terraform/modules/postgres/main.tf`, wired from
`db_deletion_protection` in `terraform/variables.tf`, **default `true`**), so
a real full teardown that would delete the catalog is a deliberate two-step:
disable protection, then destroy. This is documented in
[`docs/operations.md`](operations.md).

### 5. SR-3 (admin/REST surface bound to localhost or disabled): met by a packet filter, not a bind address

SR-3's literal text asks for the administrative/REST surface to be "bound to
localhost by default, or disabled." As built, the manager process itself
binds REST/UI on `0.0.0.0:20900`
([`terraform/templates/cloud-init.sh.tftpl`](../terraform/templates/cloud-init.sh.tftpl)
starts `qod start` with no bind-address flag, and QoD has none to offer), so
the bind address is not localhost and the surface is not disabled. What
stands in for it is the dedicated security group in
[`terraform/modules/security/main.tf`](../terraform/modules/security/main.tf):
port 20900 gets no ingress rule at all unless `rest_ui_public = true`
(default `false`), and even then only from `operator_cidr`. With the
default, nothing outside the VM can reach 20900 over the network, which is
the outcome SR-3 is protecting, reached by a packet filter rather than a
bind address.

This is functionally equivalent for the default posture but is thinner
defense-in-depth than a real localhost bind: a bind to `127.0.0.1` cannot be
reached from the network no matter what the security group says, whereas
this design has exactly one control (the security group) standing between
the admin API and the public internet. A mistake in that one control, an
operator flips `rest_ui_public` to `true` and widens `operator_cidr` further
than intended, or a future change to `modules/security/main.tf` drops the
`rest_ui` rule's guard, directly exposes the admin API with no second layer
behind it. A genuine localhost bind would not have this failure mode, since
the network path would not exist regardless of firewall state.
[`docs/hardening.md`](hardening.md) (SR-3) documents the SSH-tunnel access
path (`ssh -L 20900:localhost:20900`) as the normal way in, which is what a
real localhost bind would also require, so the operator experience matches
the spec's intent even though the underlying mechanism differs.

A native `--bind-address` (or equivalent) knob in QoD's REST/UI server would
let this deployment meet SR-3's letter directly instead of only its intent,
and would restore the missing defense-in-depth layer. That is worth raising
upstream as a QoD feature request; until it exists, the security group is
the only thing keeping this surface private.

### 6. FR-5 (instance flavor default chosen for local NVMe): defaulted for evaluation instead

FR-5 asks for "a documented default chosen for local NVMe storage." The
implementation's default, `instance_flavor = "b3-16"` in
[`terraform/variables.tf`](../terraform/variables.tf), is a `b3-*` General
Purpose flavor with no local NVMe at all; scratch falls back to the root
(Ceph-backed) disk. The flavor family FR-5 is describing, `i1-*`, does exist
and is documented as the production recommendation in the same variable's
description and in [`docs/costs.md`](costs.md) (the "Production sizing:
i1-45" section), but it is not the default.

This was a deliberate call, not an oversight: `i1-*` flavors cost roughly
4-5x what `b3-16` does (see `docs/costs.md`, 320.47 EUR/month for `i1-45`
compute alone versus 74.68 EUR/month for `b3-16`) and are the kind of
flavor a cloud provider partnership demo or a first-time evaluator should
not be defaulted into without asking for it. A reference deployment's
default is what most people who never read past `terraform apply` end up
running; optimizing that default for "cheap enough to try" instead of
"fast enough for production analytics" was judged the safer failure mode,
since an undersized eval is merely slow, while an oversized default before
the customer has said this is going to production is a surprise line item.
The consequence of that choice is documented rather than hidden: the
`instance_flavor` variable's description in `terraform/variables.tf` states
outright that the default "has NO local NVMe" and that DuckDB spill and
cache I/O run at Ceph-volume speed as a result, and `docs/costs.md` gives
the concrete cost and performance-relevant flavor swap (`instance_flavor =
"i1-45"`) an operator makes to get what FR-5 describes.

## Open-question resolutions

### OQ-3 (connection pooler): resolved by not adding one

The reference deployment connects the catalog straight to the cluster
endpoint and creates no
`ovh_cloud_project_database_postgresql_connection_pool` resource
(`terraform/modules/postgres/main.tf`). DuckLake's catalog relies on
session-scoped Postgres state (prepared statements, advisory locks), which
transaction-mode pooling breaks. If an operator adds a pool later, it must
be `mode = "session"`; a comment at the resource in `postgres/main.tf` says
so.

### OQ-4 (maintenance cleanup reliability): resolved by asserting, not by a separate verify script

An earlier plan draft named a standalone `qod-maint-verify.sh` script for
this. That script does not exist in the implementation. Instead, the
assertion lives directly in `test/smoke.sh`'s `ac7` function: it records the
bucket's object count and total byte size before triggering a forced
maintenance run, waits for the run to complete, records the same numbers
after, and fails loudly (`OQ-4 ALERT: maintenance ran but reclaimed
nothing`) if neither the object count nor the total size decreased. This
means a silent no-op in `ducklake_cleanup_old_files()` against the external
Postgres catalog is caught by the smoke test rather than assumed away.

### OQ-5 (certificate strategy): resolved as a `tls_mode` input

`tls_mode` (default `"self-signed"`) lets the edge auto-generate its
FlightSQL certificate at boot; `"provided"` writes operator-supplied PEM
material from Terraform variables
(`terraform/templates/cloud-init.sh.tftpl`, the `tls_cert_pem` /
`tls_key_pem` block). No ACME integration is implemented: it would require a
delegated DNS zone, which this reference deployment cannot assume for an
arbitrary customer account.
