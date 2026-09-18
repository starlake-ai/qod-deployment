# Hardening: security posture of the OVHcloud single-node deployment

This documents each security requirement from the spec (SR-1 through SR-6),
the mechanism that implements it in this stack, and how to verify it on a
live deployment. The SR-1 and SR-6 verification commands are the same checks
`test/smoke.sh` runs as part of AC-5 and AC-8, respectively; SR-2, SR-3, SR-4,
and SR-5 are additional manual checks not covered by the test suite.

## SR-1: refuses to start with default credentials

**Mechanism.** `/usr/local/bin/qod-preflight`, installed by the cloud-init
script, runs as `ExecStartPre` on `quack-on-demand.service` before the
manager process starts. It rejects an empty, `admin`, `password`, `changeme`
or `qod` value for `QOD_ADMIN_PASSWORD`, rejects a password shorter than 12
characters, rejects an empty `QOD_PG_PASSWORD`, rejects a `QOD_API_KEY`
shorter than 20 characters, and rejects a `QOD_SESSION_JWT_SECRET` shorter
than 32 characters. Any of these failures prints `PREFLIGHT REFUSED: ...` to
stderr and exits 78. The unit sets `RestartPreventExitStatus=78`, so systemd
does not loop-restart the service into the same failure; it stays down and
the reason is in the journal.

This is enforced independently of Terraform: `admin_password` also has a
`terraform.tfvars` validation rule (>= 12 chars, not `admin`), but the
preflight check is what actually gates the service at boot, on the host,
every time it starts.

**Verify:**

```bash
ssh ubuntu@"$IP" sudo journalctl -u quack-on-demand -n 20 --no-pager | grep 'PREFLIGHT REFUSED'
```

(Expect a match only after deliberately setting a bad `QOD_ADMIN_PASSWORD`
and restarting; on a healthy deployment there is no such line.)

## SR-2: TLS on the FlightSQL edge

**Mechanism.** The `tls_mode` variable controls the certificate source for
the FlightSQL edge (port 31338), with `PROXY_TLS_ENABLED=true` always set.

- `tls_mode = "self-signed"` (the default): the certificate directory
  `/var/lib/qod/quack-on-demand/certs/` is left empty at boot and QoD
  generates its own self-signed certificate. This is encrypted but not
  authenticated: a client can be intercepted by anything able to redirect the
  TCP connection, because there is no trust anchor to validate against.
  Clients must connect with `QOD_TLS_VERIFY=false`. This is fine for
  evaluation, not for production.
- `tls_mode = "provided"`: set `tls_cert_pem` and `tls_key_pem` to a real
  certificate chain and key (Terraform sensitive variables, SR-6). Cloud-init
  writes them to `${STATE_ROOT}/quack-on-demand/certs/server-cert.pem` and
  `server-key.pem` (private key `chmod 600`), and clients can then connect
  with certificate verification on. This is the production posture and is
  the only one of the two that resists a man-in-the-middle.

**Rotating a certificate** (either mode, once issued): replace the two PEM
files in `/var/lib/qod/quack-on-demand/certs/` on the host and restart the
service:

```bash
ssh ubuntu@"$IP" sudo systemctl restart quack-on-demand
```

**Verify** (shows which certificate the edge is presenting):

```bash
echo | openssl s_client -connect "$IP:31338" 2>/dev/null | openssl x509 -noout -subject -issuer
```

## SR-3: REST/UI closed by default

**Mechanism.** The manager binds REST/UI on port 20900 on all interfaces, but
the security group only opens an ingress rule for 20900 when
`rest_ui_public = true` (default `false`), and even then only from
`operator_cidr`. With the default, the packet filter is what keeps the
management plane private: the only way in is `ssh -L 20900:localhost:20900
ubuntu@<ip>`, which is why the quickstart's tenant/pool setup goes through a
tunnel rather than talking to the endpoint directly. Setting
`rest_ui_public = true` is a deliberate escape hatch (for example, for a
management proxy already restricted to `operator_cidr`); it does not open the
port beyond `operator_cidr`.

**Verify** (from a host outside `operator_cidr`, port should not open unless
`rest_ui_public = true`):

```bash
nc -z -w5 "$IP" 20900 && echo "REACHABLE" || echo "CLOSED (expected default)"
```

## SR-4: firewall default-denies FlightSQL

**Mechanism.** `flightsql_allowed_cidrs` (a list, default `[]`) drives one
security-group ingress rule per CIDR for port 31338. With the default empty
list, a fresh `terraform apply` opens no path to FlightSQL at all: nobody can
connect until the operator lists CIDRs explicitly. SSH (port 22) is separately
scoped to the single `operator_cidr`. Widen access by adding CIDRs to
`flightsql_allowed_cidrs` in `terraform.tfvars` and re-running
`terraform apply`; the security group module reconciles the rule set exactly
to the list you supply. Setting it to `["0.0.0.0/0"]` is possible but is a
conscious decision the operator has to write down, not something that
happens by omission.

**Verify** (from a host whose IP is not in `flightsql_allowed_cidrs`, this
should time out):

```bash
nc -zv -w5 "$IP" 31338
```

## SR-5: object storage credential scoped to one bucket

**Mechanism.** `modules/s3/main.tf` provisions a dedicated OVH Public Cloud
user (`objectstore_operator` role) and attaches this exact bucket policy,
naming only the DuckLake bucket as a resource:

```json
{
  "Statement": [{
    "Sid": "QodDucklakeRW",
    "Effect": "Allow",
    "Action": [
      "s3:GetObject",
      "s3:PutObject",
      "s3:DeleteObject",
      "s3:ListBucket",
      "s3:ListMultipartUploadParts",
      "s3:ListBucketMultipartUploads",
      "s3:AbortMultipartUpload",
      "s3:GetBucketLocation"
    ],
    "Resource": [
      "arn:aws:s3:::<bucket-name>",
      "arn:aws:s3:::<bucket-name>/*"
    ]
  }]
}
```

There is no `Resource: "*"` and no separate statement granting account-wide
access, so this credential cannot list, read or write any other bucket in the
project, including one created later.

**Verify** (retrieve the credential from the host, never from Terraform
output, and confirm a different bucket is denied):

```bash
AWS_ACCESS_KEY_ID=$(ssh ubuntu@"$IP" sudo grep '^QOD_S3_ACCESS_KEY_ID=' /etc/quack-on-demand.env | cut -d= -f2) \
AWS_SECRET_ACCESS_KEY=$(ssh ubuntu@"$IP" sudo grep '^QOD_S3_SECRET_ACCESS_KEY=' /etc/quack-on-demand.env | cut -d= -f2) \
aws --endpoint-url "$(terraform output -raw s3_endpoint)" s3 ls s3://some-other-bucket-in-the-project
```

(Expect an access-denied error; the same credential should succeed against
`terraform output -raw ducklake_bucket`.)

## SR-6: secrets never land in a world-readable place

**Mechanism**, three parts:

- **Metadata lockdown.** Cloud-init installs an nftables rule before anything
  else runs: any local process other than root (`meta skuid != 0`) is dropped
  from reaching `169.254.169.254`, the OpenStack metadata service that would
  otherwise hand back the raw user-data script (and the secrets interpolated
  into it) to any unprivileged local process.
- **Root-only env file.** All secrets (DB password, S3 keys, API key, session
  JWT secret, admin password) live in `/etc/quack-on-demand.env`, written
  under `umask 077` and explicitly `chmod 600`, owned by root; systemd hands
  the values to the `qod` service user only via `EnvironmentFile=`, so no
  other local user can read them.
- **No secret outputs.** `outputs.tf` deliberately exposes no
  `admin_password`, `api_key` or S3 credential output; the retrieval path is
  SSH plus `sudo grep` on the host, never a Terraform output or state read.

**Verify** (each is one of the AC-8 checks in `test/smoke.sh`):

```bash
# metadata is blocked for non-root
ssh ubuntu@"$IP" sudo -u nobody curl -s --max-time 5 http://169.254.169.254/openstack/latest/user_data | grep -q QOD_ADMIN_PASSWORD && echo "LEAK: user_data readable" || echo "OK: metadata blocked"
# (expect: OK: metadata blocked)

# env file is root-only
ssh ubuntu@"$IP" stat -c '%a %U' /etc/quack-on-demand.env
# (expect: 600 root)

# no secret in terraform outputs
terraform output -json | grep -i -E 'password|secret|api_key'
# (expect no output)
```

## What is NOT hardened

This stack covers the security requirements above and nothing more. In
particular, it does not set up:

- **OS auto-updates.** The base image and its packages are not kept patched
  by this deployment; applying OS security updates is the customer's
  responsibility. See `docs/operations.md` for the patching procedure.
- **fail2ban** or any other SSH brute-force mitigation on port 22.
- **An audit daemon** (`auditd` or equivalent) for host-level audit logging.
