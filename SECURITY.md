# Security policy

These stacks open network ports, create cloud credentials and hand secrets to virtual machines, so we take security reports seriously and would rather hear about a problem privately first.

## Reporting a vulnerability

Please **do not open a public issue** for a security problem. Instead, use GitHub's private reporting: on this repository, go to **Security**, then **Report a vulnerability**. Only the maintainers can see the report.

Please include:

- the stack (for example `terraform/gcp/fleet`) and the commit you deployed;
- the variables that matter to the problem, with secrets and real addresses removed;
- what you observed, and what you expected instead.

We aim to acknowledge a report within 5 working days and to agree on a fix and a disclosure date with you. We credit reporters in the release notes unless you prefer otherwise.

A vulnerability in the QoD gateway itself, rather than in how these stacks deploy it, belongs in the [qod repository](https://github.com/starlake-ai/qod/security).

## What we consider in scope

- A port or service reachable from outside the ranges the variables allow (`operator_cidr`, `flightsql_allowed_cidrs`, `private_access_cidrs`), or from the internet in `network_mode = "private"`.
- The REST API or admin UI reachable without an SSH tunnel while `rest_ui_public = false`.
- A credential with broader access than the stack needs, for example a storage credential that reaches more than the deployment's own bucket.
- A secret written somewhere it should not be: logs, outputs not marked sensitive, world-readable files on the VM.
- TLS that can be skipped or weakened without an explicit setting.

## Known limitations, not vulnerabilities

These are documented behaviours:

- Terraform state contains the generated secrets (database passwords, storage credentials, session keys). Keep it out of Git, which the `.gitignore` does, and use an encrypted remote backend for team use.
- On the VM stacks, secrets reach the VMs through cloud-init user data, which anyone allowed to read the instance's metadata in your cloud account can see. The Cloud Run stack uses Secret Manager instead.
- The default certificate is self-signed. Clients have to skip verification or pin its fingerprint until you provide your own certificate.
- On the VM stacks, the REST API and admin UI on port 20900 speak plain HTTP. Reach them through the SSH tunnel, or keep `rest_ui_public` limited to a range you trust.
- Inside a fleet, managers and workers talk plain HTTP over the private network, as each fleet README describes.

## Supported versions

Security fixes go into the `main` branch. Redeploy from the latest `main` to pick them up.
