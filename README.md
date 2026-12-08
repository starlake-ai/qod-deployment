# Quack on Demand deployments

**Ready-to-run Terraform and Docker Compose stacks for [Quack on Demand](https://github.com/starlake-ai/qod) on AWS, Google Cloud, Azure, OVHcloud and Coolify.** One `terraform apply` gives you a secured, durable QoD gateway: DuckLake data in the cloud's object storage, the catalog in managed PostgreSQL, and Arrow Flight SQL, DuckDB Quack and the admin UI ready for your clients.

[![CI](https://github.com/starlake-ai/qod-deployment/actions/workflows/ci.yml/badge.svg)](https://github.com/starlake-ai/qod-deployment/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-Apache%202.0-blue.svg)](LICENSE)
[![Discord](https://img.shields.io/badge/discord-join-5865F2?logo=discord&logoColor=white)](https://discord.gg/rmNHUsJMxK)

> Just want to try QoD on your laptop? `uvx qod@latest serve --demo` runs the whole gateway locally, no cloud needed. See the [QoD README](https://github.com/starlake-ai/qod#readme). This repository is for running it on your own infrastructure.

## Pick a deployment

| Target | Stack | What you get |
| --- | --- | --- |
| **AWS** | [`terraform/aws/single-node`](terraform/aws/single-node/) | One EC2 instance, RDS PostgreSQL, S3 |
| | [`terraform/aws/fleet`](terraform/aws/fleet/) | 2+ active-active managers and N workers behind a Network Load Balancer |
| | [`terraform/aws/kubernetes`](terraform/aws/kubernetes/) | Amazon EKS with NVMe query nodes, RDS, S3 or S3 Express One Zone, CloudWatch; no static keys |
| **Google Cloud** | [`terraform/gcp/single-node`](terraform/gcp/) | One Compute Engine VM, Cloud SQL, GCS |
| | [`terraform/gcp/fleet`](terraform/gcp/fleet/) | 2+ active-active managers and N workers behind a load balancer |
| | [`terraform/gcp/cloud-run`](terraform/gcp/cloud-run/) | A Cloud Run service: no VM, no SSH, one HTTPS URL for REST, Flight SQL and DuckDB Quack |
| | [`terraform/gcp/kubernetes`](terraform/gcp/kubernetes/) | GKE: private nodes, a local-SSD query pool, Cloud SQL, GCS (optional Anywhere Cache), Cloud Monitoring and Cloud Logging |
| **Azure** | [`terraform/azure/single-node`](terraform/azure/) | One VM, Azure Database for PostgreSQL, Blob Storage |
| | [`terraform/azure/fleet`](terraform/azure/fleet/) | 2+ active-active managers and N workers behind a load balancer |
| | [`terraform/azure/kubernetes`](terraform/azure/kubernetes/) | AKS, Flexible Server, Blob Storage through Workload Identity, Azure Monitor |
| **OVHcloud** | [`terraform/ovhcloud/single-node`](terraform/ovhcloud/) | One Public Cloud instance, managed PostgreSQL, Object Storage |
| | [`terraform/ovhcloud/fleet`](terraform/ovhcloud/fleet/) | 2+ active-active managers and N workers behind a load balancer |
| | [`terraform/ovhcloud/kubernetes`](terraform/ovhcloud/kubernetes/) | Managed Kubernetes (MKS) on a vRack network: private managed PostgreSQL, Object Storage (standard or High Performance), Prometheus and Grafana, logs to Logs Data Platform or Loki |
| **Kubernetes** | [`terraform/onprem/kubernetes`](terraform/onprem/kubernetes/) | Your own Kubernetes or k3s cluster: bundled PostgreSQL and S3 store, Prometheus, Loki and Grafana |
| **Coolify** | [`coolify`](coolify/) | Docker Compose on an existing Coolify host, with bundled PostgreSQL and a seeded demo |

**Which one?** Start with **single-node**: it is the simplest to run and plenty for most teams. Move to **fleet** when you need managers that survive the loss of a VM, or more query capacity than one machine gives. Choose **Cloud Run** if you would rather not manage a VM at all. Choose **Coolify** if you already run a Coolify host. Choose **Kubernetes** if you already run a cluster on your own hardware, or want QoD on GKE.

## Quick start

Every Terraform stack follows the same flow. Each stack's README walks through it step by step, including how to reach the admin UI and connect clients.

```bash
git clone https://github.com/starlake-ai/qod-deployment.git
cd qod-deployment/terraform/aws/single-node   # or any other stack

cp terraform.tfvars.example terraform.tfvars
# edit terraform.tfvars: the example marks what is required, typically your IP
# (operator_cidr), an SSH public key, an admin password, and the client ranges
# allowed to query (flightsql_allowed_cidrs)

terraform init
terraform apply
terraform output                              # endpoints, connection strings, credentials
```

You need Terraform 1.7 or newer and credentials for the cloud you deploy to.

## Same options on every cloud

The single-node stacks share three setup options, so moving between clouds means changing the provider, not relearning the stack:

| Variable | Values (default first) | What changes |
| --- | --- | --- |
| `ducklake_storage` | `s3`, `local` | DuckLake data in the cloud's object storage, or on a persistent disk attached to the VM |
| `postgres_mode` | `managed`, `local` | Catalog in the cloud's managed PostgreSQL, or in a PostgreSQL container on the VM, listening on 127.0.0.1 only |
| `network_mode` | `public`, `private` | A public IP, or a private address only, with egress through a NAT gateway |

The fleet stacks add `manager_count` (default 2) and `worker_count` (default 3). Every stack pins the QoD release it deploys with `qod_version`.

## Secure by default

- **Nothing is reachable until you say so.** `flightsql_allowed_cidrs` is empty by default, so no client can connect until you list your ranges. SSH is open to `operator_cidr` only.
- **The admin surface stays private.** The REST API and admin UI (port 20900) are reached through an SSH tunnel unless you set `rest_ui_public = true`, which opens them to `operator_cidr` only.
- **TLS on the query edge.** Flight SQL and DuckDB Quack use TLS, with a self-signed certificate by default. Most stacks accept your own certificate with `tls_mode = "provided"`.
- **Generated secrets.** Database passwords, storage credentials and session keys are generated by Terraform, and storage credentials are scoped to the deployment's own bucket.

Terraform state holds those generated secrets. The `.gitignore` keeps `*.tfstate` and `*.tfvars` out of Git. For team use, move state to an encrypted remote backend.

## Repository layout

```
terraform/
  aws/        single-node/  fleet/  kubernetes/ modules/
  gcp/        single-node/  fleet/  cloud-run/  kubernetes/  modules/
  azure/      single-node/  fleet/  kubernetes/  modules/
  ovhcloud/   single-node/  fleet/  kubernetes/ modules/
  onprem/     kubernetes/
  modules/    qod-kubernetes/   shared by every Kubernetes stack
coolify/      Docker Compose files and the Coolify guide
```

Each stack directory is a self-contained Terraform root module with its own README, `terraform.tfvars.example` and tests.

## Tests

Every stack has a `terraform test` suite that runs against mocked providers: no cloud account, no credentials, no cost.

```bash
cd terraform/gcp/fleet
terraform init -backend=false
terraform test
```

CI runs `terraform fmt -check`, `terraform validate` and `terraform test` on every stack for each pull request.

## Contributing

Contributions are welcome, from fixing a typo to adding a new cloud. Read [CONTRIBUTING.md](CONTRIBUTING.md) to get started. Bugs in the QoD gateway itself belong in the [qod repository](https://github.com/starlake-ai/qod/issues). For questions, join us on [Discord](https://discord.gg/rmNHUsJMxK).

Please report security problems privately, as described in [SECURITY.md](SECURITY.md).

## License

[Apache License 2.0](LICENSE).
