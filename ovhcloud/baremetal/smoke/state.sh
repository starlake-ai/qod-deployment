#!/usr/bin/env bash
# Section 9, "State placement".

# host_script ARGS...: run a host-side script from stdin as root. It loads
# /etc/qod/qod.env ON the host, so no secret crosses ssh argv.
host_script() { host "sudo bash -s -- $*"; }

s1_pg_databases() {
  local dbs
  dbs="$(host_script <<'EOF2'
set -euo pipefail
. /opt/qod-deploy/lib/common.sh
load_env_file /etc/qod/qod.env
PGPASSWORD="$QOD_PG_PASSWORD" PGCONNECT_TIMEOUT=10 psql -XAt \
  "host=$QOD_PG_HOST port=$QOD_PG_PORT user=$QOD_PG_USER dbname=defaultdb sslmode=require" \
  -c 'SELECT datname FROM pg_database'
EOF2
)" || { echo "listing databases on managed PG failed"; return 1; }
  grep -qx "$R_QOD_PG_DBNAME" <<<"$dbs" || { echo "control-plane db $R_QOD_PG_DBNAME missing"; return 1; }
  grep -qx "$DEMO_DB" <<<"$dbs" || { echo "tenant-db $DEMO_DB missing"; return 1; }
}

s1_no_local_state() {
  local extra rc=0
  extra="$(host "sudo find /var/lib/qod -type f -size +1M ! -path '*/cache/*' ! -name '*.jar' ! -path '*/.duckdb/*' ! -path '*/certs/*' 2>/dev/null | head")" \
    || { echo "find on the host failed"; return 1; }
  [ -z "$extra" ] || { echo "unexpected files on host: $extra"; return 1; }
  host "pgrep -x postgres >/dev/null" || rc=$?
  case "$rc" in
    1) return 0 ;;
    0) echo "a local postgres is running"; return 1 ;;
    *) echo "cannot tell whether a local postgres runs (ssh/pgrep rc=$rc)"; return 1 ;;
  esac
}

s2_parquet_on_s3() {
  local n s3n
  n="$(host "sudo find / /fastdisk -xdev -name '*.parquet' 2>/dev/null | wc -l" | tr -d ' ')" \
    || { echo "find on the host failed"; return 1; }
  [[ "$n" =~ ^[0-9]+$ ]] || { echo "bad count '$n'"; return 1; }
  [ "$n" -eq 0 ] || { echo "$n parquet files on the host"; return 1; }
  # Parquet objects in the managed bucket, staging prefix excluded (it is emptied after the load).
  s3n="$(host_script <<'EOF2'
set -euo pipefail
. /opt/qod-deploy/lib/common.sh
load_env_file /etc/qod/qod.env
keys="$(aws_as QOD_MANAGED_STORE_ACCESS_KEY_ID QOD_MANAGED_STORE_SECRET_ACCESS_KEY \
  "$QOD_MANAGED_STORE_ENDPOINT" s3api list-objects-v2 --bucket "$QOD_MANAGED_STORE_BUCKET" \
  --query "Contents[?ends_with(Key, '.parquet')].Key" --output text)"
printf '%s\n' "$keys" | tr '\t' '\n' | grep '\.parquet$' | grep -vc '^qod-staging/' || true
EOF2
)" || { echo "listing the managed bucket failed"; return 1; }
  s3n="$(tail -1 <<<"$s3n")"
  [[ "$s3n" =~ ^[0-9]+$ ]] && [ "$s3n" -gt 0 ] || { echo "no parquet object in the managed bucket (count '$s3n')"; return 1; }
}

s2_spill_on_nvme() {
  local out
  # The edge protects temp_directory against tenant changes (LockdownScreen.scala:49), so the
  # effective value cannot be read back portably; verify what QoD is told and what the disk is.
  out="$(mgmt --json database list --tenant "$DEMO_TENANT")" || { echo "cannot list databases"; return 1; }
  jq -e --arg d "$DEMO_DB" \
    '[.. | objects | select(.name? == $d) | .initSql? // empty] | any(contains("/fastdisk/duckdb-tmp"))' \
    <<<"$out" >/dev/null || { echo "init-sql of $DEMO_DB does not set temp_directory to /fastdisk/duckdb-tmp"; return 1; }
  out="$(host "sudo /opt/qod-deploy/preflight.sh 2>&1")" || true
  grep -q '^PASS fastdisk$' <<<"$out" || { echo "preflight fastdisk check did not pass"; return 1; }
}

# managed_objects PREFIX: number of objects under PREFIX in the managed bucket (host side).
managed_objects() {
  local n
  [[ "$1" =~ ^[A-Za-z0-9_.-]+/$ ]] || { echo "unsafe prefix '$1'" >&2; return 1; }
  n="$(host_script "'$1'" <<'EOF2'
set -euo pipefail
. /opt/qod-deploy/lib/common.sh
load_env_file /etc/qod/qod.env
aws_as QOD_MANAGED_STORE_ACCESS_KEY_ID QOD_MANAGED_STORE_SECRET_ACCESS_KEY \
  "$QOD_MANAGED_STORE_ENDPOINT" s3api list-objects-v2 --bucket "$QOD_MANAGED_STORE_BUCKET" \
  --prefix "$1" --query KeyCount --output text
EOF2
)" || return 1
  n="$(tail -1 <<<"$n")"
  [[ "$n" =~ ^[0-9]+$ ]] || return 1
  echo "$n"
}

put_marker() { # put_marker PREFIX
  [[ "$1" =~ ^[A-Za-z0-9_.-]+/$ ]] || return 1
  host_script "'$1'" <<'EOF2'
set -euo pipefail
. /opt/qod-deploy/lib/common.sh
load_env_file /etc/qod/qod.env
printf 'smoke' | aws_as QOD_MANAGED_STORE_ACCESS_KEY_ID QOD_MANAGED_STORE_SECRET_ACCESS_KEY \
  "$QOD_MANAGED_STORE_ENDPOINT" s3 cp - "s3://$QOD_MANAGED_STORE_BUCKET/${1}smoke-marker" --only-show-errors
EOF2
}

prefix_purged() { [ "$(managed_objects "$1" 2>/dev/null)" = 0 ]; }

PURGE_DB="${DEMO_TENANT}_purgecheck"

# S3: versioning stays off (preflight), and deleting a managed tenant-db with
# --purge-managed-data makes its prefix eligible at once; the purge worker sweeps
# every purgeSweepSec=300 (application.conf:578), so allow 900s.
s3_versioning_and_purge() {
  local out err prefix dp rc=0
  out="$(host "sudo /opt/qod-deploy/preflight.sh 2>&1")" || true
  grep -q '^PASS managed_versioning_off$' <<<"$out" || { echo "versioning check failed"; return 1; }
  if ! err="$(mgmt database create --tenant "$DEMO_TENANT" --name purgecheck --kind ducklake --managed-storage --encrypted 2>&1 >/dev/null)"; then
    grep -q '^error: 409' <<<"$err" || { echo "create failed: $err"; return 1; }
  fi
  out="$(mgmt --json database list --tenant "$DEMO_TENANT")" || { echo "cannot list databases"; return 1; }
  dp="$(jq -r --arg d "$PURGE_DB" '[.. | objects | select(.name? == $d) | .dataPath? // empty] | first // empty' <<<"$out")"
  prefix="${dp#s3://"$R_QOD_MANAGED_STORE_BUCKET"/}"
  [[ "$dp" == "s3://$R_QOD_MANAGED_STORE_BUCKET/"* && "$prefix" == */ ]] \
    || { mgmt database delete --tenant "$DEMO_TENANT" --name "$PURGE_DB" --purge-managed-data >/dev/null 2>&1 || true
         echo "unexpected managed data path '$dp'"; return 1; }
  put_marker "$prefix" || rc=1
  if [ "$rc" = 0 ]; then
    [ "$(managed_objects "$prefix" 2>/dev/null)" -ge 1 ] || { echo "marker object not visible under $prefix"; rc=1; }
  fi
  if ! err="$(mgmt database delete --tenant "$DEMO_TENANT" --name "$PURGE_DB" --purge-managed-data 2>&1 >/dev/null)"; then
    echo "delete failed: $err"; return 1
  fi
  [ "$rc" = 0 ] || return 1
  wait_until 900 prefix_purged "$prefix" || { echo "prefix $prefix still holds objects 900s after purge delete"; return 1; }
}

group_state() {
  if selected S1; then
    check S1a "control-plane and tenant-db databases on managed PG" s1_pg_databases
    check S1b "nothing durable on the host besides config and TLS" s1_no_local_state
  fi
  if selected S2; then
    check S2a "all parquet on Object Storage" s2_parquet_on_s3
    check S2b "spill directory configured on local NVMe" s2_spill_on_nvme
  fi
  if selected S3; then
    check S3 "managed root unversioned; tenant-db delete purges its prefix" s3_versioning_and_purge
  fi
}
