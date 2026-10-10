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

# Temp files holding SQL (some with passwords) are removed on every exit path
# (the EXIT trap is installed in main only, so sourcing for tests stays clean).
TMPFILES=()
LOAD_URL=""   # set while parquet is staged in the bucket, so the trap can clean it
cleanup_all() {
  [ "${#TMPFILES[@]}" -eq 0 ] || rm -f "${TMPFILES[@]}"
  if [ -n "$LOAD_URL" ]; then
    managed_s3 s3 rm --recursive --quiet "$LOAD_URL" >/dev/null 2>&1 || true
    LOAD_URL=""
  fi
  rm -rf "$STAGING"
}
mk_tmp() { # mk_tmp VAR: mode-600 temp file, path stored in VAR
  local f
  f="$(mktemp)"; chmod 600 "$f"; TMPFILES+=("$f")
  printf -v "$1" '%s' "$f"
}

qod_ensure() {
  local err
  if err="$(qod "$@" 2>&1 >/dev/null)"; then echo "created: $*"; return 0; fi
  if grep -q '^error: 409' <<<"$err"; then echo "exists: $*"; return 0; fi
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
  local -a tm=()
  [ -z "${ADMIN_TIMEOUT:-}" ] || tm=(timeout "$ADMIN_TIMEOUT")
  # Bash prefix assignments, not `env VAR=...`: the password must never be in any argv.
  QOD_HOST="$QOD_DEPLOY_DOMAIN" QOD_PORT=31338 QOD_TLS=true QOD_TLS_VERIFY=true \
  QOD_TENANT="$DEMO_TENANT" QOD_POOL="$DEMO_POOL" QOD_USER="$QOD_ADMIN_USERNAME" \
  QOD_PASSWORD="$QOD_ADMIN_PASSWORD" QOD_SUPERUSER=true \
    ${tm[@]+"${tm[@]}"} qod sql "$@"
}

# already_done ERR: true when an admin SQL error only says the object/grant exists.
# QoD texts: "role 'x' already exists in tenant" (PoolSupervisor.scala:3180),
# "row policy already exists on ..." (AdminStatementExecutor.scala:469),
# "column policy already exists on ..." (AdminStatementExecutor.scala:536).
already_done() { grep -qiE 'already (exists|granted|a member|has)' <<<"$1"; }

# admin_stmt N SQL: run one statement; success or "already ..." counts as done.
# Only used for statements that hold no secret.
admin_stmt() {
  local n="$1" err
  if err="$(admin_sql "$2" 2>&1 >/dev/null)"; then
    # Only CREATE statements fail with "already exists" on a re-run, so a successful
    # CREATE is a real change. GRANTs are upserts in QoD and succeed silently every
    # run: announcing them would make every re-run look like a change.
    case "$2" in CREATE*) echo "created: statement $n" ;; esac
    return 0
  fi
  if already_done "$err"; then echo "exists: statement $n"; return 0; fi
  printf '%s\n' "$err" >&2
  die "SQL statement $n failed"
}

rbac_statements() { # one statement per line, comments stripped, trailing ; removed
  render_rbac_sql | sed -E 's/--.*$//' | awk 'BEGIN{RS=";"} {gsub(/[ \t\n]+/," "); sub(/^ /,""); sub(/ $/,""); if ($0!="") print}'
}

ensure_rbac() {
  local n=0 stmt
  while IFS= read -r stmt; do
    n=$((n + 1))
    admin_stmt "$n" "$stmt"
  done < <(rbac_statements)
  log "rbac: $n statements applied or already present"
}

# probe_tpch: 0 loaded, 1 definitely absent, 2 any other failure (message in PROBE_ERR).
PROBE_ERR=""
probe_tpch() {
  if PROBE_ERR="$(ADMIN_TIMEOUT=60 admin_sql "SELECT count(*) FROM $DEMO_SCHEMA.lineitem" 2>&1 >/dev/null)"; then return 0; fi
  if grep -qiE '(table|schema).*does not exist' <<<"$PROBE_ERR"; then return 1; fi
  return 2
}

# wait_probe: poll until the pool answers with a definite loaded/absent verdict.
# Returns that verdict; dies at the deadline (nodes still starting or really broken).
wait_probe() {
  local rc
  for _ in $(seq 1 "${PROBE_TRIES:-60}"); do
    rc=0; probe_tpch || rc=$?
    [ "$rc" -ne 2 ] && return "$rc"
    sleep "${PROBE_SLEEP:-5}"
  done
  printf '%s\n' "$PROBE_ERR" >&2
  die "pool $DEMO_POOL gave no definite answer to the TPC-H probe; not reloading"
}

load_tpch() {
  local url="s3://$QOD_MANAGED_STORE_BUCKET/$STAGING_PREFIX" tmp
  rm -rf "$STAGING"; install -d -o qod -g qod -m 700 "$STAGING"
  sudo -u qod -H env UV_CACHE_DIR=/var/lib/qod/cache/uv \
    /usr/local/bin/uv run --no-project --with "duckdb==$DUCKDB_PY_PIN" \
    python3 "$HERE/provision/gen_tpch.py" "$STAGING" 1
  LOAD_URL="$url"
  managed_s3 s3 cp --recursive --quiet "$STAGING" "$url"
  mk_tmp tmp; render_load_sql "$url" >"$tmp"
  local rc=0
  admin_sql --file "$tmp" || rc=$?
  managed_s3 s3 rm --recursive --quiet "$url" || warn "could not clean staging prefix $url"
  LOAD_URL=""
  rm -rf "$STAGING"
  [ "$rc" -eq 0 ] || die "TPC-H load failed (staging cleaned up); see README.md, Troubleshooting, TPC-H load fails"
  log "changed: TPC-H SF1 loaded into $DEMO_DB.$DEMO_SCHEMA"
}

# pool_id: id of the demo pool (qod pool list takes no options in v0.9.11).
pool_id() {
  local out
  out="$(qod --json pool list)" || die "cannot list pools"
  jq -r --arg t "$DEMO_TENANT" --arg p "$DEMO_POOL" \
    '[.. | objects | select(.tenant? == $t and .pool? == $p)] | first | .id // empty' <<<"$out"
}

# user_id NAME: id of a tenant user, empty when absent.
user_id() {
  local out
  out="$(qod --json user list --tenant "$DEMO_TENANT")" || die "cannot list users"
  jq -r --arg n "$1" '[.. | objects | select(.username? == $n)] | first | .id // empty' <<<"$out"
}

# pool_access_present UID POOLID: true when the user already holds CONNECT on that
# pool or on every pool of the tenant (poolId null). The grant is not idempotent in
# QoD (unique index qodstate_pool_permission_user_unique), so it is checked first.
pool_access_present() {
  local out
  out="$(qod --json pool permission list --tenant "$DEMO_TENANT" --user-id "$1")" \
    || die "cannot list pool permissions"
  jq -e --arg p "$2" '[.. | objects | select(has("userId")) | select(.poolId == null or .poolId == $p)] | length > 0' \
    <<<"$out" >/dev/null
}

ensure_user() { # ensure_user NAME ROLE PASSWORD_VAR
  local name="$1" role="$2" pwvar="$3" tmp pw q="'" uid created=0
  uid="$(user_id "$name")"
  if [ -n "$uid" ]; then
    echo "exists: user $name"
  else
    mk_tmp tmp
    # The password reaches qod only inside a mode-600 file; SQL password literals
    # are redacted from statement history by QoD.
    pw="${!pwvar}"; pw="${pw//$q/$q$q}"
    printf "CREATE USER %s PASSWORD '%s' ROLES %s GROUPS qod_no_pools;\n" "$name" "$pw" "$role" >"$tmp"
    admin_sql --file "$tmp" || die "creating user $name failed"
    echo "created: user $name"
    created=1
  fi
  # Repair a half-finished earlier run: role membership is idempotent in QoD,
  # the pool grant is not, so it is issued only when absent.
  admin_stmt "user-$name-role" "GRANT ROLE $role TO USER $name"
  if [ "$created" = 1 ] || ! pool_access_present "$uid" "$(pool_id)"; then
    admin_stmt "user-$name-pool" "GRANT CONNECT ON POOL $DEMO_POOL TO USER $name"
    echo "created: pool access of $name"
  else
    echo "exists: pool access of $name"
  fi
}

wait_ready() {
  for _ in $(seq 1 120); do curl -fsS http://127.0.0.1:20900/ready >/dev/null 2>&1 && return 0; sleep 5; done
  die "manager not ready after 600s: journalctl -u qod-manager"
}

main() {
  [ "$(id -u)" = 0 ] || die "run as root"
  trap cleanup_all EXIT
  load_env_file "${QOD_ENV_FILE:-/etc/qod/qod.env}"
  export QOD_MANAGER_URL=http://127.0.0.1:20900 QOD_API_KEY
  wait_ready

  local mem cpus sizing nodes threads memlim init_sql out cur rc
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
  out="$(qod --json pool list)" || die "cannot list pools"
  cur="$(jq -r --arg t "$DEMO_TENANT" --arg p "$DEMO_POOL" \
    '[.. | objects | select(.tenant? == $t and .pool? == $p)] | first | .minNodes // empty' <<<"$out")"
  if [ -n "$cur" ] && [ "$cur" != "$nodes" ]; then
    warn "pool $DEMO_POOL has $cur nodes, this host sizes to $nodes; pool left unchanged"
  fi

  # The verdict also waits for nodes to come back after an init-sql restart.
  rc=0; wait_probe || rc=$?
  if [ "$rc" -eq 0 ]; then
    echo "exists: TPC-H data"
  else
    load_tpch
  fi

  ensure_rbac
  ensure_user alice analyst QOD_DEMO_ANALYST_PASSWORD
  ensure_user bob engineer QOD_DEMO_ENGINEER_PASSWORD
  log "provision-demo: done"
}

[ "${PROVISION_SOURCE_ONLY:-0}" = 1 ] || main "$@"
