#!/usr/bin/env bash
# Render-verification for the cloud-init template. Renders
# ../terraform/templates/cloud-init.sh.tftpl for both tls_mode values through
# a throwaway Terraform config (templatefile() only, no provider needed) and
# checks the result is syntactically valid bash, shellcheck-clean, free of
# unrendered "$$" template-escape leftovers, and carries a hostile-character
# admin password byte-literally into the quoted env-file heredoc (proving the
# quoting in the real template holds under adversarial input, not just the
# happy path).
#
#   ./render-check.sh
#
# Runnable from any cwd; exits 0 only if every check below prints PASS.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TFTPL="$SCRIPT_DIR/../terraform/templates/cloud-init.sh.tftpl"
[ -f "$TFTPL" ] || { echo "cloud-init template not found: $TFTPL" >&2; exit 2; }

need() { command -v "$1" >/dev/null 2>&1 || { echo "missing prerequisite: $1" >&2; exit 2; }; }
need terraform
need shellcheck
need bash
need awk
need sed

SCRATCH="$(mktemp -d)"
cleanup() { rm -rf "$SCRATCH"; }
trap cleanup EXIT

# Deliberately hostile: $, backticks, a backslash, a double quote, an
# embedded single quote, a semicolon and a comment marker. If any of this got
# shell-expanded or truncated on its way into the rendered script, the
# byte-literal check below catches it.
HOSTILE_PW='Sup3r$3cr3t`cmd`\"'"'"'; DROP TABLE x;--'
DUMMY_CERT=$'-----BEGIN CERTIFICATE-----\nMIIBRENDERCHECKDUMMYCERT==\n-----END CERTIFICATE-----'
DUMMY_KEY=$'-----BEGIN PRIVATE KEY-----\nMIIRENDERCHECKDUMMYKEY==\n-----END PRIVATE KEY-----'

FAILED=0
pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; FAILED=1; }

run_tf() {
  local logfile="$SCRATCH/tf.log"
  if ! "$@" >"$logfile" 2>&1; then
    cat "$logfile" >&2
    return 1
  fi
}

write_scratch_config() {
  cat >"$SCRATCH/main.tf" <<'HCL'
variable "tls_mode" {
  type = string
}

variable "admin_password" {
  type = string
}

variable "tls_cert_pem" {
  type    = string
  default = ""
}

variable "tls_key_pem" {
  type    = string
  default = ""
}

output "rendered" {
  sensitive = true
  value = templatefile("__TFTPL_PATH__", {
    qod_version                  = "0.9.2"
    pg_host                      = "pg-render-check.database.example.test"
    pg_port                      = 20184
    pg_user                      = "qod"
    pg_password                  = "render-check-pg-password"
    s3_bucket                    = "render-check-bucket"
    s3_endpoint                  = "s3.gra.io.cloud.ovh.net"
    s3_region                    = "gra"
    s3_access_key_id             = "RENDERCHECKACCESSKEYID"
    s3_secret_access_key         = "render-check-s3-secret-access-key"
    api_key                      = "render-check-api-key-0123456789ab"
    session_jwt_secret           = "render-check-session-jwt-secret-0123456789abcdef"
    admin_username               = "admin@localhost.local,admin"
    admin_password               = var.admin_password
    duckdb_memory_fraction       = 0.6
    maintenance_enabled          = true
    maintenance_min_interval_min = 30
    tls_mode                     = var.tls_mode
    tls_cert_pem                 = var.tls_cert_pem
    tls_key_pem                  = var.tls_key_pem
  })
}
HCL
  sed -i.bak "s|__TFTPL_PATH__|$TFTPL|" "$SCRATCH/main.tf"
  rm -f "$SCRATCH/main.tf.bak"
}

render_mode() {
  local mode="$1" outfile="$2"
  (
    cd "$SCRATCH"
    export TF_VAR_tls_mode="$mode"
    export TF_VAR_admin_password="$HOSTILE_PW"
    if [ "$mode" = "provided" ]; then
      export TF_VAR_tls_cert_pem="$DUMMY_CERT"
      export TF_VAR_tls_key_pem="$DUMMY_KEY"
    fi
    terraform apply -auto-approve -input=false -no-color >"$SCRATCH/apply-$mode.log" 2>&1
    terraform output -raw rendered
  ) >"$outfile"
}

check_render() {
  local mode="$1" file="$2"

  local synerr
  if synerr="$(bash -n "$file" 2>&1)"; then
    pass "$mode: bash -n syntax check"
  else
    fail "$mode: bash -n syntax check"
    printf '%s\n' "$synerr" >&2
  fi

  local sc_out
  if sc_out="$(shellcheck -S warning -e SC2154 "$file" 2>&1)"; then
    pass "$mode: shellcheck -S warning -e SC2154"
  else
    fail "$mode: shellcheck -S warning -e SC2154"
    printf '%s\n' "$sc_out" >&2
  fi

  if grep -qF '$$' "$file"; then
    fail "$mode: no literal \$\$ left over from template-escape rendering"
  else
    pass "$mode: no literal \$\$ left over from template-escape rendering"
  fi

  local env_block
  env_block="$(sed -n "/^cat > \/etc\/quack-on-demand\.env <<'ENVEOF'\$/,/^ENVEOF\$/p" "$file")"
  if [ -n "$env_block" ] && grep -qF "$HOSTILE_PW" <<<"$env_block"; then
    pass "$mode: hostile admin password carried byte-literally into the env-file section"
  else
    fail "$mode: hostile admin password NOT found byte-literally in the env-file section"
  fi
}

write_scratch_config
run_tf terraform -chdir="$SCRATCH" init -input=false -no-color

for MODE in self-signed provided; do
  echo "--- tls_mode=$MODE ---"
  OUTFILE="$SCRATCH/rendered-$MODE.sh"
  if ! render_mode "$MODE" "$OUTFILE"; then
    fail "$MODE: terraform failed to render the template"
    continue
  fi
  check_render "$MODE" "$OUTFILE"
done

if [ "$FAILED" -eq 0 ]; then
  echo "render-check: ALL PASS"
else
  echo "render-check: SOME CHECKS FAILED" >&2
fi
exit "$FAILED"
