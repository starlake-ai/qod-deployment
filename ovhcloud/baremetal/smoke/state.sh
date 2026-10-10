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

# S1b: no database or data-shaped file on the host, by type first, by size second.
# What `qod start` legitimately writes (v0.9.11, with HOME=XDG_DATA_HOME=/var/lib/qod
# and JAR_CACHE_DIR=/var/lib/qod/cache from qod-manager.service):
#   - cache dir platformdirs.user_cache_dir("qod") = /var/lib/qod/.cache/qod and JAR_CACHE_DIR:
#     manager jars, Temurin JRE, duckdb CLI and libduckdb, spawn scripts
#     (cli/src/qod_cli/commands/start.py:242-249, launcher.py:60-66,158-161,380-388).
#   - data dir platformdirs.user_data_dir("qod") = /var/lib/qod/qod, "certs/ and relative
#     paths" (start.py:265-269, launcher.py:164-169); QOD_DUCKLAKE_DATA_PATH defaults to
#     <data dir>/ducklake/data (start.py:269) and must stay EMPTY here (managed S3 storage).
#   - /var/lib/qod/.duckdb/extensions (DuckDB home of the node processes), uv cache
#     (/var/lib/qod/cache/uv, set by provision-demo.sh), TLS copies under certs/.
#   - /fastdisk/duckdb-tmp holds spill files only while a query runs: allowed, size reported.
s1_no_local_state() {
  local out
  out="$(host "sudo bash -s" <<'EOF2'
set -u
roots="/var/lib/qod /fastdisk"
find $roots -xdev \( -path /var/lib/qod/cache -o -path /var/lib/qod/.cache \
    -o -path /var/lib/qod/.duckdb/extensions -o -path /var/lib/qod/qod/certs \
    -o -path /var/lib/qod/certs -o -path /fastdisk/duckdb-tmp \) -prune -o \
  \( \( -type f \( -name '*.duckdb' -o -name '*.db' -o -name '*.sqlite*' -o -name '*.wal' \
        -o -name '*.ducklake' -o -name '*.parquet' -o -name PG_VERSION -o -size +1M \) \) \
     -o \( -type d \( -iname 'pgdata*' -o -iname 'postgres*' \) \) \) -print 2>/dev/null | head -20
if pgrep -x postgres >/dev/null; then echo "RUNNING: a local postgres process"; fi
spill=0
[ -d /fastdisk/duckdb-tmp ] && spill="$(du -sk /fastdisk/duckdb-tmp | cut -f1)"
echo "SPILL_KIB=$spill"
echo "DONE"
EOF2
)" || { echo "host scan failed (ssh or sudo)"; return 1; }
  grep -qx DONE <<<"$out" || { echo "host scan did not complete"; return 1; }
  echo "INFO spill directory holds $(sed -n 's/^SPILL_KIB=//p' <<<"$out") KiB right now"
  out="$(grep -vE '^(SPILL_KIB=|DONE$)' <<<"$out" || true)"
  if [ -n "$out" ]; then echo "unexpected state on the host:"; echo "$out"; return 1; fi
  return 0
}

# s2_parquet_on_s3: no parquet on any local filesystem, and parquet objects exist
# under demo_tpch's managed prefix.
s2_parquet_on_s3() {
  local n s3n prefix
  n="$(host "sudo bash -s" <<'EOF2'
set -u
mounts="$(findmnt -rn -o TARGET -t ext4,xfs,btrfs)" || { echo "ERR findmnt"; exit 0; }
[ -n "$mounts" ] || { echo "ERR no local filesystems found"; exit 0; }
total=0
while IFS= read -r m; do
  c="$(find "$m" -xdev -name '*.parquet' 2>/dev/null | wc -l)"
  total=$((total + c))
done <<<"$mounts"
echo "COUNT=$total"
EOF2
)" || { echo "host scan failed"; return 1; }
  grep -q '^ERR' <<<"$n" && { echo "$n"; return 1; }
  n="$(sed -n 's/^COUNT=//p' <<<"$n")"
  [[ "$n" =~ ^[0-9]+$ ]] || { echo "bad parquet count '$n'"; return 1; }
  [ "$n" -eq 0 ] || { echo "$n parquet files on local filesystems"; return 1; }
  prefix="$(managed_prefix_of "$DEMO_DB")" || return 1
  [[ "$prefix" =~ ^[A-Za-z0-9_.-]+/$ ]] || { echo "unexpected data path prefix '$prefix' for $DEMO_DB"; return 1; }
  s3n="$(host_script "'$prefix'" <<'EOF2'
set -euo pipefail
. /opt/qod-deploy/lib/common.sh
load_env_file /etc/qod/qod.env
keys="$(aws_as QOD_MANAGED_STORE_ACCESS_KEY_ID QOD_MANAGED_STORE_SECRET_ACCESS_KEY \
  "$QOD_MANAGED_STORE_ENDPOINT" s3api list-objects-v2 --bucket "$QOD_MANAGED_STORE_BUCKET" \
  --prefix "$1" --query "Contents[?ends_with(Key, '.parquet')].Key" --output text)"
c="$(printf '%s\n' "$keys" | tr '\t' '\n' | grep -c '\.parquet$' || true)"
echo "S3COUNT=$c"
EOF2
)" || { echo "listing the managed bucket failed"; return 1; }
  s3n="$(sed -n 's/^S3COUNT=//p' <<<"$s3n" | tail -1)"
  [[ "$s3n" =~ ^[0-9]+$ ]] && [ "$s3n" -gt 0 ] || { echo "no parquet object under $prefix (count '$s3n')"; return 1; }
}

# s2_spill_on_nvme: the EFFECTIVE temp_directory on a serving node is the NVMe path
# (current_setting is a plain DuckDB function; superusers are not subject to
# LockdownScreen, LockdownScreen.scala:10-11,158-162), and preflight's fastdisk
# check (non-rotational device, writable by qod) passes. Observing an actual spill
# stays manual.
s2_spill_on_nvme() {
  local out val
  out="$(sql_admin "SELECT current_setting('temp_directory')" --csv 2>&1)" \
    || { echo "current_setting query failed: $out"; return 1; }
  val="$(tail -1 <<<"$out" | tr -d '\r"')"
  [ "$val" = /fastdisk/duckdb-tmp ] || { echo "effective temp_directory is '$val'"; return 1; }
  out="$(host "sudo /opt/qod-deploy/preflight.sh 2>&1")" || true
  grep -q '^PASS fastdisk$' <<<"$out" || { echo "preflight fastdisk check did not pass"; return 1; }
}

# managed_prefix_of DBNAME: bucket key prefix of a managed tenant-db, from its dataPath.
managed_prefix_of() {
  local out dp
  out="$(mgmt --json database list --tenant "$DEMO_TENANT")" || { echo "cannot list databases" >&2; return 1; }
  dp="$(jq -r --arg d "$1" '[.. | objects | select(.name? == $d) | .dataPath? // empty] | first // empty' <<<"$out")"
  [[ "$dp" == "s3://$R_QOD_MANAGED_STORE_BUCKET/"* ]] || { echo "unexpected data path '$dp' for $1" >&2; return 1; }
  echo "${dp#s3://"$R_QOD_MANAGED_STORE_BUCKET"/}"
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
  local out err prefix rc=0 retain="${R_QOD_MANAGED_STORE_RETAIN_DAYS:-}"
  if [ -n "$retain" ] && [ "$retain" != 7 ]; then
    echo "QOD_MANAGED_STORE_RETAIN_DAYS=$retain, the docs state the QoD default of 7"; return 1
  fi
  echo "INFO retention window: ${retain:-7} days (QoD default 7); this check uses the immediate --purge-managed-data path"
  out="$(host "sudo /opt/qod-deploy/preflight.sh 2>&1")" || true
  grep -q '^PASS managed_versioning_off$' <<<"$out" || { echo "versioning check failed"; return 1; }
  if ! err="$(mgmt database create --tenant "$DEMO_TENANT" --name purgecheck --kind ducklake --managed-storage --encrypted 2>&1 >/dev/null)"; then
    grep -q '^error: 409' <<<"$err" || { echo "create failed: $err"; return 1; }
  fi
  if ! prefix="$(managed_prefix_of "$PURGE_DB")"; then
    mgmt database delete --tenant "$DEMO_TENANT" --name "$PURGE_DB" --purge-managed-data >/dev/null 2>&1 || true
    return 1
  fi
  if [[ ! "$prefix" =~ ^[A-Za-z0-9_.-]+/$ ]]; then
    mgmt database delete --tenant "$DEMO_TENANT" --name "$PURGE_DB" --purge-managed-data >/dev/null 2>&1 || true
    echo "unexpected prefix '$prefix'"; return 1
  fi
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
  if selected S1a; then check S1a "control-plane and tenant-db databases on managed PG" s1_pg_databases; fi
  if selected S1b; then check S1b "no database or data-shaped file on the host outside the allow-list" s1_no_local_state; fi
  if selected S2a; then check S2a "all parquet on Object Storage, none on local filesystems" s2_parquet_on_s3; fi
  if selected S2b; then
    check S2b "effective temp_directory is the NVMe spill dir (an actual spill stays manual)" s2_spill_on_nvme
  fi
  if selected S3; then
    check S3 "managed root unversioned; tenant-db delete purges its prefix" s3_versioning_and_purge
  fi
}
