#!/usr/bin/env bash
# Provision the demo on a running qod-manager (spec section 7). Idempotent:
# every object is created only if missing; budgets are re-applied only if they
# changed (an init-sql update restarts the database's nodes).
#   sudo /opt/qod-deploy/provision-demo.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh"
# shellcheck source=lib/sizing.sh
. "$HERE/lib/sizing.sh"

# DEMO_* names are reused verbatim by smoke/lib.sh.
DEMO_TENANT=demo DEMO_NAME=tpch DEMO_DB=demo_tpch DEMO_POOL=bi DEMO_SCHEMA=tpch1
DUCKDB_PY_PIN="1.5.6"
STAGING=/var/lib/qod/staging/tpch
STAGING_PREFIX=qod-staging/tpch

# Temp files holding SQL (some with passwords) are removed on every exit path.
TMPFILES=()
cleanup_tmp() { [ "${#TMPFILES[@]}" -eq 0 ] || rm -f "${TMPFILES[@]}"; }
trap cleanup_tmp EXIT
mk_tmp() { # mk_tmp VAR: mode-600 temp file, path stored in VAR
  local f
  f="$(mktemp)"; chmod 600 "$f"; TMPFILES+=("$f")
  printf -v "$1" '%s' "$f"
}

qod_ensure() {
  local err
  if err="$(qod "$@" 2>&1 >/dev/null)"; then echo "created: $*"; return 0; fi
  if [[ "$err" == "error: 409"* ]]; then echo "exists: $*"; return 0; fi
  printf '%s\n' "$err" >&2; return 1
}

json_has_name() {
  jq -e --arg n "$2" '[.. | objects | (.name? // empty), (.username? // empty)] | index($n) != null' \
    <<<"$1" >/dev/null
}

init_sql_for() { echo "SET memory_limit='${1}GB'; SET threads=$2; SET temp_directory='/fastdisk/duckdb-tmp';"; }

render_rbac_sql() {
  sed -e "s/{{DB}}/$DEMO_DB/g" -e "s/{{SCHEMA}}/$DEMO_SCHEMA/g" "$HERE/provision/rbac-roles.sql.tmpl"
}

render_load_sql() { sed -e "s|{{STAGING}}|$1|g" "$HERE/provision/load-tpch.sql.tmpl"; }

managed_s3() { # managed_s3 aws-args...: AWS CLI with the managed-store credentials
  aws_as QOD_MANAGED_STORE_ACCESS_KEY_ID QOD_MANAGED_STORE_SECRET_ACCESS_KEY "$QOD_MANAGED_STORE_ENDPOINT" "$@"
}

admin_sql() { # admin_sql --file FILE | admin_sql "SQL"; superuser over the edge, password via env
  env QOD_HOST="$QOD_DEPLOY_DOMAIN" QOD_PORT=31338 QOD_TLS=true QOD_TLS_VERIFY=true \
      QOD_TENANT="$DEMO_TENANT" QOD_POOL="$DEMO_POOL" QOD_USER="$QOD_ADMIN_USERNAME" \
      QOD_PASSWORD="$QOD_ADMIN_PASSWORD" QOD_SUPERUSER=true \
      qod sql "$@"
}

load_tpch() {
  local url="s3://$QOD_MANAGED_STORE_BUCKET/$STAGING_PREFIX" tmp
  rm -rf "$STAGING"; install -d -o qod -g qod -m 700 "$STAGING"
  sudo -u qod -H env UV_CACHE_DIR=/var/lib/qod/cache/uv \
    /usr/local/bin/uv run --no-project --with "duckdb==$DUCKDB_PY_PIN" \
    python3 "$HERE/provision/gen_tpch.py" "$STAGING" 1
  managed_s3 s3 cp --recursive --quiet "$STAGING" "$url"
  mk_tmp tmp; render_load_sql "$url" >"$tmp"
  local rc=0
  admin_sql --file "$tmp" || rc=$?
  managed_s3 s3 rm --recursive --quiet "$url" || warn "could not clean staging prefix $url"
  rm -rf "$STAGING"
  [ "$rc" -eq 0 ] || die "TPC-H load failed (staging cleaned up); see Task 16 Step 2 notes"
  log "changed: TPC-H SF1 loaded into $DEMO_DB.$DEMO_SCHEMA"
}

ensure_user() { # ensure_user NAME ROLE PASSWORD_VAR
  local name="$1" role="$2" pwvar="$3" tmp list pw q="'"
  list="$(qod --json user list --tenant "$DEMO_TENANT")" || die "cannot list users"
  if json_has_name "$list" "$name"; then echo "exists: user $name"; return 0; fi
  mk_tmp tmp
  # The password reaches qod only inside a mode-600 file; SQL password literals
  # are redacted from statement history by QoD.
  pw="${!pwvar}"; pw="${pw//$q/$q$q}"
  printf "CREATE USER %s PASSWORD '%s' ROLES %s GROUPS qod_no_pools;\nGRANT CONNECT ON POOL %s TO USER %s;\n" \
    "$name" "$pw" "$role" "$DEMO_POOL" "$name" >"$tmp"
  admin_sql --file "$tmp" || die "creating user $name failed"
  echo "created: user $name"
}

wait_ready() {
  for _ in $(seq 1 120); do curl -fsS http://127.0.0.1:20900/ready >/dev/null 2>&1 && return 0; sleep 5; done
  die "manager not ready after 600s: journalctl -u qod-manager"
}

wait_pool() {
  for _ in $(seq 1 60); do admin_sql "SELECT 1" >/dev/null 2>&1 && return 0; sleep 5; done
  die "pool $DEMO_POOL does not answer after 300s"
}

main() {
  [ "$(id -u)" = 0 ] || die "run as root"
  load_env_file "${QOD_ENV_FILE:-/etc/qod/qod.env}"
  export QOD_MANAGER_URL=http://127.0.0.1:20900 QOD_API_KEY
  wait_ready

  local mem cpus sizing nodes threads memlim init_sql out
  mem=$(( $(awk '/MemTotal/{print $2}' /proc/meminfo) / 1024 / 1024 ))
  cpus="$(nproc)"
  sizing="$(compute_sizing "$mem" "$cpus")" || die "cannot size the host"
  read -r nodes threads memlim < <(sed -E 's/NODES=([0-9]+) THREADS=([0-9]+) MEMORY_LIMIT_GIB=([0-9]+)/\1 \2 \3/' <<<"$sizing")
  init_sql="$(init_sql_for "$memlim" "$threads")"
  log "host ${mem}GiB/${cpus} cpus -> $sizing"

  qod_ensure tenant create "$DEMO_TENANT"
  qod_ensure database create --tenant "$DEMO_TENANT" --name "$DEMO_NAME" --kind ducklake \
    --managed-storage --encrypted --init-sql "$init_sql"
  out="$(qod --json database list --tenant "$DEMO_TENANT")" || die "cannot list databases"
  if ! jq -e --arg s "$init_sql" '[.. | objects | .initSql? // empty] | index($s) != null' <<<"$out" >/dev/null; then
    qod database update --tenant "$DEMO_TENANT" --name "$DEMO_DB" --init-sql "$init_sql" \
      || die "init-sql update failed"
    log "changed: init-sql of $DEMO_DB"
  fi
  qod_ensure pool create --tenant "$DEMO_TENANT" --db "$DEMO_DB" --pool "$DEMO_POOL" \
    --size "$nodes" --dual "$nodes" --min-nodes "$nodes" --max-nodes "$nodes"
  wait_pool

  if admin_sql "SELECT count(*) FROM $DEMO_SCHEMA.lineitem" >/dev/null 2>&1; then
    echo "exists: TPC-H data"
  else
    load_tpch
  fi

  out="$(qod --json role list --tenant "$DEMO_TENANT")" || die "cannot list roles"
  if json_has_name "$out" analyst; then
    echo "exists: roles"
  else
    local tmp; mk_tmp tmp; render_rbac_sql >"$tmp"
    admin_sql --file "$tmp" || die "RBAC setup failed"
    log "changed: roles, row policy and column mask"
  fi
  ensure_user alice analyst QOD_DEMO_ANALYST_PASSWORD
  ensure_user bob engineer QOD_DEMO_ENGINEER_PASSWORD
  log "provision-demo: done"
}

[ "${PROVISION_SOURCE_ONLY:-0}" = 1 ] || main "$@"
