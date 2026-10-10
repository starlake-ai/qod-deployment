#!/usr/bin/env bash
# Pre-boot checks (spec section 7). Full mode, as root before first start:
#   sudo /opt/qod-deploy/preflight.sh
# Boot mode, from qod-manager's ExecStartPre (env already loaded by systemd):
#   preflight.sh --boot    -> exit 78 on failure, which stops the restart loop
#   (a certificate expiring within 24h only warns in boot mode; caddy-cert-hook.sh
#   restarts a manager left failed by a missing or expired certificate)
set -euo pipefail
# Boot mode must never fail with anything but 78 (stops the systemd restart loop).
BOOT_FAIL=1
case " $* " in *" --boot "*) trap 'exit 78' ERR; BOOT_FAIL=78 ;; esac

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh" || exit "$BOOT_FAIL"
# shellcheck source=lib/env.sh
. "$HERE/lib/env.sh" || exit "$BOOT_FAIL"

pg_query() { # pg_query SQL [sslmode] [dbname]; password via env, never argv
  PGPASSWORD="$QOD_PG_PASSWORD" PGCONNECT_TIMEOUT=10 psql -XAt \
    "host=$QOD_PG_HOST port=$QOD_PG_PORT user=$QOD_PG_USER dbname=${3:-defaultdb} sslmode=${2:-require}" -c "$1"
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
  local v
  v="$(pg_query "SELECT rolcreatedb FROM pg_roles WHERE rolname = current_user" 2>&1)" \
    || { echo "cannot query pg_roles: $(tail -n 3 <<<"$v")"; return 1; }
  [ "$v" = t ] || { echo "$QOD_PG_USER lacks CREATEDB"; return 1; }
}

# QoD v0.9.11 connects to a maintenance database to CREATE DATABASE: `qod start` uses
# QOD_PG_ADMIN_DB (cli/src/qod_cli/commands/start.py:32,88-97, fails silently), the control plane
# bootstrap, DuckLakeInitializer and spawn-quack-node.sh use PG_ADMIN_DB
# (ControlPlaneBootstrap.scala:35, DuckLakeInitializer.scala:102, scripts/spawn-quack-node.sh:145),
# and tenant-db CREATE/DROP DATABASE is hardcoded to `postgres` (Main.scala:391-392,
# DbAdmin.scala:104). OVHcloud managed PG ships `defaultdb`, so `postgres` may not exist.
check_pg_admin_db() {
  local seen=" " v d label out bad=0
  for v in HARDCODED QOD_PG_ADMIN_DB PG_ADMIN_DB; do
    if [ "$v" = HARDCODED ]; then d=postgres; label="tenant-db CREATE DATABASE, hardcoded"
    else d="${!v:-postgres}"; label="$v"; fi
    [[ "$d" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || { echo "$v is not a plain database name"; bad=1; continue; }
    case "$seen" in *" $d "*) continue ;; esac
    seen="$seen$d "
    out="$(pg_query "SELECT 1" require "$d" 2>&1)" && [ "$out" = 1 ] \
      || { echo "cannot connect to database '$d' ($label): $(tail -n 1 <<<"$out")"; bad=1; }
  done
  [ "$bad" = 0 ] && return 0
  echo "QoD v0.9.11 creates tenant-db databases from the 'postgres' database (hardcoded). As the managed PG admin (avnadmin) run: CREATE DATABASE postgres; If that is not possible, open an issue on starlake-ai/quack-on-demand (spec section 3) instead of working around it."
  return 1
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
    "${QOD_MANAGED_STORE_ENDPOINT:-}" get-bucket-versioning --bucket "${QOD_MANAGED_STORE_BUCKET:-}" 2>&1)" \
    || { echo "cannot read bucket versioning: $(tail -n 3 <<<"$out")"; return 1; }
  status="$(sed -n 's/.*"Status": *"\([A-Za-z]*\)".*/\1/p' <<<"$out")"
  [ -z "$status" ] || { echo "versioning is $status on $QOD_MANAGED_STORE_BUCKET: it must never have been enabled"; return 1; }
}

check_dns() {
  local resolved me
  resolved="$(getent ahostsv4 "$QOD_DEPLOY_DOMAIN" 2>&1 | awk 'NR==1{print $1}')" \
    || { echo "getent failed for $QOD_DEPLOY_DOMAIN"; return 1; }
  [ -n "$resolved" ] || { echo "$QOD_DEPLOY_DOMAIN does not resolve"; return 1; }
  me="$(host_public_ip 2>&1)" || { echo "cannot determine this host's public IP: $me"; return 1; }
  [ -n "$me" ] || { echo "cannot determine this host's public IP"; return 1; }
  [ "$resolved" = "$me" ] || { echo "$QOD_DEPLOY_DOMAIN resolves to $resolved, this host is $me"; return 1; }
}

check_ports_free() {
  systemctl is-active --quiet qod-manager && return 0
  local p bad=0 listening
  listening="$(ss -Hltnp 2>&1)" || { echo "ss failed: $(tail -n 3 <<<"$listening")"; return 1; }
  for p in 20900 31338 9494; do
    if grep -qE "[:.]${p}[[:space:]]" <<<"$listening"; then echo "port $p is already in use"; bad=1; fi
  done
  grep -qE "[:.]443[[:space:]].*caddy" <<<"$listening" || { echo "443 is not served by caddy"; bad=1; }
  return "$bad"
}

check_java() {
  local out major
  out="$(java -version 2>&1)" || { echo "java not runnable: $(tail -n 3 <<<"$out")"; return 1; }
  major="$(sed -n 's/.*version "\([0-9][0-9]*\)\(\.\([0-9][0-9]*\)\)\{0,1\}.*/\1 \3/p' <<<"$out" | head -1)"
  local a b
  read -r a b <<<"$major"
  [ "$a" = 1 ] && a="${b:-0}"
  [ -n "$a" ] && [ "$a" -ge 21 ] 2>/dev/null || { echo "Java 21+ required, found: $(head -1 <<<"$out")"; return 1; }
}

check_downloads_reachable() {
  local u
  for u in "https://github.com/starlake-ai/quack-on-demand/releases" "https://extensions.duckdb.org"; do
    curl -fsS -o /dev/null --max-time 10 -I "$u" || curl -sS -o /dev/null --max-time 10 "$u" \
      || { echo "$u not reachable: the manager jar or DuckDB extensions cannot be provisioned"; return 1; }
  done
}

check_fastdisk() {
  local d=/fastdisk/duckdb-tmp dev rota
  [ -d "$d" ] || { echo "$d does not exist: run install.sh"; return 1; }
  dev="$(findmnt -no SOURCE --target "$d" 2>/dev/null)" && [ -n "$dev" ] \
    || { echo "cannot resolve the device behind $d"; return 1; }
  rota="$(lsblk -ndo ROTA -s "$dev" 2>&1)" || { echo "lsblk failed for $dev: $(tail -n 3 <<<"$rota")"; return 1; }
  [ -n "$rota" ] || { echo "lsblk reported no devices for $dev"; return 1; }
  ! grep -qE '^[[:space:]]*1[[:space:]]*$' <<<"$rota" || { echo "$d is on a rotational disk"; return 1; }
  sudo -u qod test -w "$d" 2>/dev/null || [ "$(id -un)" = qod ] \
    || { echo "$d not writable by qod"; return 1; }
}

# check_tls_files [MIN_VALID_SECONDS]: full mode refuses a certificate valid for less than
# 24h; boot mode passes 0 (only an expired one is refused) and warns separately, so a
# renewal that lands late never keeps the manager down.
check_tls_files() {
  local c="${PROXY_TLS_CERT_CHAIN:-}" k="${PROXY_TLS_PRIVATE_KEY:-}" min="${1:-86400}"
  [ -s "$c" ] && [ -s "$k" ] || { echo "TLS files missing ($c, $k): is Caddy holding a certificate yet? see journalctl -u caddy"; return 1; }
  head -1 "$k" | grep -qx -- '-----BEGIN PRIVATE KEY-----' || { echo "$k is not PKCS8 (run caddy-cert-hook.sh)"; return 1; }
  [ "$(openssl x509 -in "$c" -noout -pubkey 2>/dev/null)" = "$(openssl pkey -in "$k" -pubout 2>/dev/null)" ] \
    || { echo "$k does not match the certificate $c"; return 1; }
  openssl x509 -in "$c" -noout -checkend 0 >/dev/null || { echo "$c has expired"; return 1; }
  openssl x509 -in "$c" -noout -checkend "$min" >/dev/null || { echo "$c expires within 24h"; return 1; }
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
    run_check tls_files check_tls_files 0
    if [ -s "${PROXY_TLS_CERT_CHAIN:-}" ] \
       && openssl x509 -in "$PROXY_TLS_CERT_CHAIN" -noout -checkend 0 >/dev/null 2>&1 \
       && ! openssl x509 -in "$PROXY_TLS_CERT_CHAIN" -noout -checkend 86400 >/dev/null 2>&1; then
      echo "WARN tls_files: $PROXY_TLS_CERT_CHAIN expires within 24h (starting anyway; check Caddy renewal: journalctl -u caddy)"
    fi
    [ "$FAILED" -eq 0 ] || { echo "preflight: $FAILED failed, refusing to start"; exit 78; }
    exit 0
  fi
  [ "$(id -u)" = 0 ] || die "run as root"
  load_env_file "${QOD_ENV_FILE:-/etc/qod/qod.env}"
  run_check env check_env
  run_check pg_tls check_pg_tls
  run_check pg_cleartext_refused check_pg_cleartext_refused
  run_check pg_createdb check_pg_createdb
  run_check pg_admin_db check_pg_admin_db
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
