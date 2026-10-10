#!/usr/bin/env bash
# Pre-boot checks (spec section 7). Full mode, as root before first start:
#   sudo /opt/qod-deploy/preflight.sh
# Boot mode, from qod-manager's ExecStartPre (env already loaded by systemd):
#   preflight.sh --boot    -> exit 78 on failure, which stops the restart loop
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh"
# shellcheck source=lib/env.sh
. "$HERE/lib/env.sh"

pg_query() { # pg_query SQL [sslmode]; password via env, never argv
  PGPASSWORD="$QOD_PG_PASSWORD" PGCONNECT_TIMEOUT=10 psql -XAt \
    "host=$QOD_PG_HOST port=$QOD_PG_PORT user=$QOD_PG_USER dbname=defaultdb sslmode=${2:-require}" -c "$1"
}

s3api() { # s3api ACCESS_KEY_VAR SECRET_VAR ENDPOINT args...
  local ak="$1" sk="$2" ep="$3"; shift 3
  aws_as "$ak" "$sk" "$ep" s3api "$@"
}

host_public_ip() { ip -4 -o route get 1.1.1.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p'; }

check_env() { local out; out="$(validate_env)" || { printf '%s\n' "$out"; return 1; }; }

check_pg_tls() {
  local ssl; ssl="$(pg_query "SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()" 2>&1)" \
    || { echo "cannot reach $QOD_PG_HOST:$QOD_PG_PORT over TLS: $ssl"; return 1; }
  [ "$ssl" = t ] || { echo "session is not encrypted (pg_stat_ssl.ssl=$ssl)"; return 1; }
}

check_pg_cleartext_refused() {
  if pg_query "SELECT 1" disable >/dev/null 2>&1; then
    echo "server accepted a cleartext connection: TLS is not enforced"; return 1
  fi
}

check_pg_createdb() {
  local v; v="$(pg_query "SELECT rolcreatedb FROM pg_roles WHERE rolname = current_user")"
  [ "$v" = t ] || { echo "$QOD_PG_USER lacks CREATEDB"; return 1; }
}

check_bucket_writable() { # bucket ak_var sk_var endpoint
  local key
  key="qod-preflight/$(date +%s)-$$"
  s3api "$2" "$3" "$4" head-bucket --bucket "$1" >/dev/null 2>&1 || { echo "bucket $1 missing or not accessible"; return 1; }
  s3api "$2" "$3" "$4" put-object --bucket "$1" --key "$key" --body /etc/hostname >/dev/null 2>&1 \
    || { echo "bucket $1 is not writable"; return 1; }
  s3api "$2" "$3" "$4" delete-object --bucket "$1" --key "$key" >/dev/null 2>&1 \
    || { echo "cannot delete from bucket $1"; return 1; }
}

check_data_bucket() {
  local b="${QOD_DUCKLAKE_DATA_PATH#s3://}"; b="${b%%/*}"
  check_bucket_writable "$b" QOD_S3_ACCESS_KEY_ID QOD_S3_SECRET_ACCESS_KEY "https://$QOD_S3_ENDPOINT"
}

check_managed_bucket() {
  check_bucket_writable "$QOD_MANAGED_STORE_BUCKET" QOD_MANAGED_STORE_ACCESS_KEY_ID \
    QOD_MANAGED_STORE_SECRET_ACCESS_KEY "$QOD_MANAGED_STORE_ENDPOINT"
}

check_managed_versioning_off() {
  local out status
  out="$(s3api QOD_MANAGED_STORE_ACCESS_KEY_ID QOD_MANAGED_STORE_SECRET_ACCESS_KEY \
    "${QOD_MANAGED_STORE_ENDPOINT:-}" get-bucket-versioning --bucket "${QOD_MANAGED_STORE_BUCKET:-}")"
  status="$(sed -n 's/.*"Status": *"\([A-Za-z]*\)".*/\1/p' <<<"$out")"
  [ -z "$status" ] || { echo "versioning is $status on $QOD_MANAGED_STORE_BUCKET: it must never have been enabled"; return 1; }
}

check_dns() {
  local resolved me
  resolved="$(getent ahostsv4 "$QOD_DEPLOY_DOMAIN" | awk 'NR==1{print $1}')"
  me="$(host_public_ip)"
  [ -n "$resolved" ] || { echo "$QOD_DEPLOY_DOMAIN does not resolve"; return 1; }
  [ "$resolved" = "$me" ] || { echo "$QOD_DEPLOY_DOMAIN resolves to $resolved, this host is $me"; return 1; }
}

check_ports_free() {
  systemctl is-active --quiet qod-manager && return 0
  local p bad=0 listening
  listening="$(ss -Hltnp)"
  for p in 20900 31338 9494; do
    if grep -qE "[:.]${p}[[:space:]]" <<<"$listening"; then echo "port $p is already in use"; bad=1; fi
  done
  grep -qE "[:.]443[[:space:]].*caddy" <<<"$listening" || { echo "443 is not served by caddy"; bad=1; }
  return "$bad"
}

check_java() {
  java -version 2>&1 | grep -qE 'version "2[1-9]' || { echo "Java 21+ not on PATH"; return 1; }
}

check_downloads_reachable() {
  local u
  for u in "https://github.com/starlake-ai/quack-on-demand/releases" "https://extensions.duckdb.org"; do
    curl -fsS -o /dev/null --max-time 10 -I "$u" || curl -sS -o /dev/null --max-time 10 "$u" \
      || { echo "$u not reachable: the manager jar or DuckDB extensions cannot be provisioned"; return 1; }
  done
}

check_fastdisk() {
  local dev rota
  dev="$(findmnt -no SOURCE --target /fastdisk/duckdb-tmp)"
  rota="$(lsblk -dno ROTA "$(lsblk -no PKNAME "$dev" 2>/dev/null | tail -1 | sed 's|^|/dev/|')" 2>/dev/null || echo 0)"
  [ "$rota" = 0 ] || { echo "/fastdisk/duckdb-tmp is on a rotational disk"; return 1; }
  sudo -u qod test -w /fastdisk/duckdb-tmp 2>/dev/null || [ "$(id -un)" = qod ] \
    || { echo "/fastdisk/duckdb-tmp not writable by qod"; return 1; }
}

check_tls_files() {
  local c="${PROXY_TLS_CERT_CHAIN:-}" k="${PROXY_TLS_PRIVATE_KEY:-}"
  [ -s "$c" ] && [ -s "$k" ] || { echo "TLS files missing ($c, $k): is Caddy holding a certificate yet? see journalctl -u caddy"; return 1; }
  head -1 "$k" | grep -qx -- '-----BEGIN PRIVATE KEY-----' || { echo "$k is not PKCS8 (run caddy-cert-hook.sh)"; return 1; }
  openssl x509 -in "$c" -noout -checkend 86400 >/dev/null || { echo "$c expires within 24h"; return 1; }
  [ -z "${QOD_DEPLOY_DOMAIN:-}" ] || openssl x509 -in "$c" -noout -checkhost "$QOD_DEPLOY_DOMAIN" | grep -q "does match" \
    || { echo "$c does not cover $QOD_DEPLOY_DOMAIN"; return 1; }
}

FAILED=0
run_check() {
  local name="$1" out; shift
  if out="$("$@" 2>&1)"; then echo "PASS $name"; else echo "FAIL $name: $out"; FAILED=$((FAILED + 1)); fi
}

main() {
  if [ "${1:-}" = --boot ]; then
    run_check env check_env
    run_check tls_files check_tls_files
    [ "$FAILED" -eq 0 ] || { echo "preflight: $FAILED failed, refusing to start"; exit 78; }
    exit 0
  fi
  [ "$(id -u)" = 0 ] || die "run as root"
  load_env_file "${QOD_ENV_FILE:-/etc/qod/qod.env}"
  run_check env check_env
  run_check pg_tls check_pg_tls
  run_check pg_cleartext_refused check_pg_cleartext_refused
  run_check pg_createdb check_pg_createdb
  run_check data_bucket check_data_bucket
  run_check managed_bucket check_managed_bucket
  run_check managed_versioning_off check_managed_versioning_off
  run_check dns check_dns
  run_check ports_free check_ports_free
  run_check java check_java
  run_check downloads_reachable check_downloads_reachable
  run_check fastdisk check_fastdisk
  run_check tls_files check_tls_files
  echo "preflight: $FAILED failed"
  [ "$FAILED" -eq 0 ]
}

[ "${PREFLIGHT_SOURCE_ONLY:-0}" = 1 ] || main "$@"
