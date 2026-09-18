# Spec: QoD sovereign-cloud native deployment reference

Status: draft
Owner: Hayssam
Target repo: TBD (suggest `qod-deploy` or `qod/deploy/` subtree)

## 1. Context

QoD currently ships two supported ways to run: `uvx qod serve` for evaluation and a
Docker Compose path. Neither is what an enterprise infrastructure team asks for when
they want to run QoD durably in their own cloud account.

Starlake has chosen a single supported production deployment shape: a native install
on a virtual machine (no container runtime) in a European sovereign cloud, with QoD
holding no durable state locally. The DuckLake catalog lives in the provider's managed
PostgreSQL service and the data lives in the provider's S3-compatible object storage.

The primary consumer of this artifact is not an end user. It is a cloud provider
partnership conversation (3DS Outscale, OVHcloud), where a working reference
architecture is the deliverable that makes the partnership concrete. End users are the
secondary audience.

## 2. Goal

A customer with a fresh cloud account can go from nothing to a running, secured,
durable QoD gateway in under 30 minutes, using `terraform apply` plus one documented
manual step, and can destroy and rebuild it without data loss.

## 3. Non-goals

- No Docker, no Kubernetes, no Helm. Those remain separately documented paths.
- No high availability. This is a single node. Loss of the VM stops service until it is
  rebuilt; it does not lose data. This limitation is documented, not engineered around.
- No multi-node routing, no pool resource limits. Scale-out remains the documented
  Kubernetes topology, out of scope here.
- No control plane, no telemetry endpoint, no licensing. The artifact is permanently
  free and Apache-2.0.
- No data migration tooling. Loading data into the lake is the customer's concern.

## 4. Deliverables

1. A Terraform module, provider-agnostic in structure, with a provider-specific
   implementation for the reference cloud and a documented porting surface.
2. A cloud-init (or equivalent) template that installs runtime prerequisites and QoD.
3. A systemd unit for the QoD service.
4. A QoD configuration template with all provider-specific values parameterised.
5. A hardening and operations document.
6. An end-to-end smoke test that proves the deployment works from zero.

## 5. Functional requirements

### 5.1 Terraform module

- FR-1. Provisions, in one `apply`: a network, a managed PostgreSQL instance, an
  S3-compatible bucket with a dedicated credential, and one compute instance.
- FR-2. The compute instance and the managed PostgreSQL instance communicate over the
  provider's private network. The database must not be reachable from the public
  internet.
- FR-3. The database is referenced by the DNS name the provider issues, never by IP.
  Managed database IPs rotate; a pinned IP is a latent outage.
- FR-4. The database port is a module input with the provider's actual default, which is
  not necessarily 5432.
- FR-5. Instance flavour is an input with a documented default chosen for local NVMe
  storage, used for the DuckDB cache and temp directory. Document the consequence if a
  flavour without local NVMe is substituted.
- FR-6. All inputs have safe defaults except credentials, which have none.
- FR-7. `terraform destroy` leaves no orphaned resources. Verified, not assumed.
- FR-8. Outputs include the gateway endpoint, the database DNS name, and the bucket
  name. Outputs must never include a secret in plaintext.
- FR-9. Provider-specific resources are isolated in a single file or submodule so that
  porting to a second sovereign cloud is a bounded change. Target: porting effort under
  one day.

### 5.2 Host provisioning

- FR-10. Resolve and document the Java runtime prerequisite. QoD is Scala 3; determine
  whether the uv-installed package bundles a runtime or whether a system JRE is
  required. If a JRE is required, cloud-init installs a pinned major version and the
  prerequisite is documented prominently. This must not be discovered by the user at
  first start.
- FR-11. QoD is installed via `uv tool install qod` at a pinned version, which is a
  module input. No unpinned installs.
- FR-12. QoD runs as a dedicated non-root system user with no login shell.
- FR-13. The cache and DuckDB temp directory are on the local NVMe volume, owned by the
  service user.

### 5.3 QoD configuration

- FR-14. The config template sets the DuckLake catalog to the managed PostgreSQL
  instance, with TLS required.
- FR-15. The config template sets the S3 endpoint, region, URL style and SSL flag
  explicitly for a non-AWS S3-compatible endpoint. These must be correct out of the box.
  A wrong URL style is the most common first-run failure against non-AWS object storage
  and it must not be left for the user to diagnose.
- FR-16. DuckDB `memory_limit` is set as a fraction of host RAM, below total, so that
  large queries spill rather than trigger the OOM killer. The fraction is an input with
  a documented default.
- FR-17. Maintenance (compaction, snapshot expiry, file cleanup) is enabled by default,
  with schedule as an input.

### 5.4 Service management

- FR-18. systemd unit with `Restart=on-failure`, a raised file descriptor limit, and
  journald logging.
- FR-19. The unit starts only after the network and the private link to the database are
  available.
- FR-20. Documented upgrade procedure: stop, install new pinned version, start. Must not
  require re-running Terraform.

## 6. Security requirements

- SR-1. The service refuses to start if authentication credentials are left at their
  default values. A warning is not sufficient. This is a native install on a VM with a
  public interface; the default-credential path must be closed at startup, not
  documented.
- SR-2. TLS is on by default on the Flight SQL listener, with the certificate source as
  an input. Document the self-signed path for evaluation and the real-certificate path
  for production, and make the distinction explicit.
- SR-3. Any administrative or REST surface is bound to localhost by default, or disabled,
  unless explicitly enabled by an input.
- SR-4. Firewall rules allow only the Flight SQL port from a caller-supplied CIDR list.
  The default CIDR list is empty, not `0.0.0.0/0`.
- SR-5. The object storage credential is scoped to the single bucket, not account-wide.
- SR-6. Secrets reach the host through the provider's secret mechanism or Terraform
  sensitive variables. No secret is written to a world-readable file, to the Terraform
  output, or to the shell history of any documented command.

## 7. Documentation deliverable

- DR-1. Quickstart: prerequisites, `terraform apply`, connect a client, run a query.
- DR-2. The explicit list of what the customer owns (the account, the VM, patching,
  uptime) and what Starlake never has access to (their data, their credentials).
- DR-3. The no-HA limitation, stated plainly, with the rebuild procedure.
- DR-4. Cost note: a worked example of monthly cost, including the point that object
  storage API calls and egress are not separately billed on this provider, contrasted
  with the equivalent hyperscaler line items.
- DR-5. Porting note: what changes to run this on a second sovereign cloud.

## 8. Acceptance criteria

The spec is met when all of the following are demonstrated on a clean account:

- AC-1. From an empty account, `terraform apply` followed by the documented manual step
  yields a QoD endpoint serving queries in under 30 minutes wall clock.
- AC-2. A Flight SQL client authenticates over TLS and returns rows from a table backed
  by object storage.
- AC-3. `terraform destroy` then `terraform apply` yields a working gateway with the
  original data intact, proving the node holds no durable state.
- AC-4. Killing the QoD process results in automatic restart and a successful query
  within 60 seconds.
- AC-5. An attempt to start with default credentials fails with a clear error.
- AC-6. The database is not reachable from outside the private network, verified from an
  external host.
- AC-7. A maintenance cycle runs on schedule and its effect is observable, with files
  compacted and space reclaimed reported.
- AC-8. No secret appears in Terraform outputs, state-adjacent logs, or any file
  readable by a non-service user.

## 9. Open questions to resolve before implementation

- OQ-1. Which sovereign cloud is the reference implementation? The port is cheap, but the
  reference should follow whichever partnership yields a commitment. Blocking on a
  partnership answer, not a technical one.
- OQ-2. Java runtime: bundled or system prerequisite? Determines FR-10 entirely.
- OQ-3. Does the managed PostgreSQL offering's connection pooler, in transaction mode,
  preserve everything the DuckLake catalog relies on? Sessi¨on-scoped state such as
  prepared statements, temporary tables or advisory locks breaks under transaction
  pooling. If it does not hold, the reference config must use session mode and the
  connection ceiling must be documented accordingly. This must be tested, not assumed.
- OQ-4. Is `ducklake_cleanup_old_files()` reliable against an external PostgreSQL catalog
  with an explicit data path? A silent no-op would mean storage grows while the operator
  believes cleanup is running. If unresolved, the maintenance job must assert that it
  reclaimed what it expected and fail loudly if it did not.
- OQ-5. Certificate strategy for the default path: self-signed with documented pinning,
  or an ACME integration?

## 10. Out of scope, noted for later

- A second provider implementation, once the first is proven.
- Kubernetes topology as the documented scale-out path.
- Outbound-pull agent seam. Worth keeping the configuration load path capable of reading
  from a pluggable source even if the only source today is a local file, so that a future
  control plane is an addition rather than a refactor. No remote source in this spec.
