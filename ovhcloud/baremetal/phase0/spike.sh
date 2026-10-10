#!/usr/bin/env bash
# Phase 0 spike (spec section 8). Run ON the bare metal host as root, after the
# OVHcloud resources exist and /etc/qod/qod.env is filled. Appends evidence
# (command + output, secrets redacted) to PHASE0.md next to this script.
#
#   sudo ./spike.sh q0 q1 q2 q4 q5     # host-only questions
#   sudo ./spike.sh q3 q5 q6           # need a transient manager (started by q3)
# Q7 runs from a laptop: see PHASE0.md.
#
# Prerequisites: install.sh has run (qod CLI, service user, /etc/qod/qod.env) and,
# for q3, the certificate is synced to /etc/qod/tls (PROXY_TLS_* and QOD_QUACK_TLS_*
# point there: `sudo systemctl start qod-cert-sync.service`, then `ls /etc/qod/tls`).
# The real qod-manager must be stopped (same ports).
# q3 never touches the production control plane: the transient manager runs with
# QOD_PG_DBNAME=qod_phase0. At the end of the run (after every question given, so
# q5 and q6 can inspect it) the pool, the tenant-db (with its PG database and managed
# prefix), the tenant and the qod_phase0 database are deleted, each with evidence.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${PHASE0_OUT:-$HERE/../PHASE0.md}"
ENV_FILE="${ENV_FILE:-/etc/qod/qod.env}"
QOD_PIN="0.9.11"
DUCKDB_PY_PIN="1.5.6"

# shellcheck source=../lib/common.sh
. "$HERE/../lib/common.sh"
load_env_file "$ENV_FILE"

# Names of environment variables that look like secrets and hold a usable value.
secret_names() {
  local k v
  while IFS= read -r k; do
    v="${!k:-}"
    [ "${#v}" -ge 4 ] || continue
    case "$v" in *$'\n'*) continue ;; esac
    printf '%s\n' "$k"
  done < <(compgen -e | grep -Ei 'PASSWORD|SECRET|TOKEN|KEY' || true)
}

redact() {
  local line k v names
  names="$(secret_names)"
  while IFS= read -r line || [ -n "$line" ]; do
    while IFS= read -r k; do
      [ -n "$k" ] || continue
      v="${!k}"
      line="${line//"$v"/<redacted:$k>}"
    done <<<"$names"
    printf '%s\n' "$line"
  done
}

LEAK_TMP=""
QOD_Q3_STARTED=0
PHASE0_CP_DB=qod_phase0
PHASE0_ENV="${PHASE0_ENV:-/run/qod-phase0.env}"
# A run that dies after q3 started still tears the transient objects down.
spike_exit() {
  local size rc=0
  if [ "$QOD_Q3_STARTED" = 1 ]; then
    size="$(wc -c <"$OUT")"
    q3_teardown
    [ -n "$LEAK_TMP" ] || LEAK_TMP="$(umask 077; mktemp)"
    ( leak_check "$size" q3_teardown ) || rc=1
  fi
  [ -z "$LEAK_TMP" ] || rm -f "$LEAK_TMP"
  [ "$rc" = 0 ] || exit 1
}
trap 'spike_exit' EXIT

# leak_check <size-before> <label>: fail closed if a secret value reached PHASE0.md.
leak_check() {
  local size="$1" label="$2" k trunc region
  [ -n "$LEAK_TMP" ] || { LEAK_TMP="$(umask 077; mktemp)"; chmod 600 "$LEAK_TMP"; }
  region="$(umask 077; mktemp)"
  tail -c +$((size + 1)) "$OUT" >"$region"
  while IFS= read -r k; do
    [ -n "$k" ] || continue
    printf '%s\n' "${!k}" >"$LEAK_TMP"
    if grep -qF -f "$LEAK_TMP" "$region"; then
      rm -f "$region"
      trunc="$(umask 077; mktemp)"
      head -c "$size" "$OUT" >"$trunc"; cat "$trunc" >"$OUT"; rm -f "$trunc"
      : >"$LEAK_TMP"
      die "secret value of $k found in the $label evidence; PHASE0.md truncated to its previous size"
    fi
  done < <(secret_names)
  rm -f "$region"
  : >"$LEAK_TMP"
}

EV_RC=0
evidence() { # evidence "<title>" cmd...   (never fails; exit code in EV_RC)
  local title="$1" out
  shift
  out="$("$@" 2>&1)" && EV_RC=0 || EV_RC=$?
  {
    printf '\n#### %s\n\n```\n$ %s\n' "$title" "$*"
    [ -z "$out" ] || printf '%s\n' "$out"
    [ "$EV_RC" -eq 0 ] || printf '[exit %s]\n' "$EV_RC"
    printf '```\n'
  } | redact >>"$OUT"
  return 0
}

note() { printf '\n%s\n' "$*" | redact >>"$OUT"; }

pg_as() { # pg_as <user> <password> <sql> [db] [sslmode]
  PGPASSWORD="$2" psql "host=$QOD_PG_HOST port=$QOD_PG_PORT user=$1 dbname=${4:-defaultdb} sslmode=${5:-require}" -XAtc "$3"
}
pg() { pg_as "$QOD_PG_USER" "$QOD_PG_PASSWORD" "$1" "${2:-defaultdb}" "${3:-require}"; }

# role_attrs <connect-user> <connect-password> <role>: attributes, or an explicit absence line.
role_attrs() {
  local row
  row="$(pg_as "$1" "$2" "SELECT rolname, rolcreatedb, rolcreaterole FROM pg_roles WHERE rolname = '$3'")" || return $?
  if [ -n "$row" ]; then printf '%s\n' "$row"; else echo "role $3 does not exist"; fi
}

q0() { echo "### Q0 (added): vRack reachability" >>"$OUT"
  evidence "private hostname resolves" getent ahostsv4 "$QOD_PG_HOST"
  evidence "pg_isready over vRack" pg_isready -h "$QOD_PG_HOST" -p "$QOD_PG_PORT" -t 5
}

q1() { echo "### Q1: CREATEDB for the admin and a dedicated qod role" >>"$OUT"
  local admin="${PHASE0_ADMIN_USER:-avnadmin}"
  evidence "$QOD_PG_USER (QOD_PG_USER) attributes: rolname, rolcreatedb, rolcreaterole" \
    pg "SELECT rolname, rolcreatedb, rolcreaterole FROM pg_roles WHERE rolname = current_user"
  evidence "$QOD_PG_USER can create a database" pg "CREATE DATABASE phase0_probe" defaultdb
  evidence "cleanup of phase0_probe" pg "DROP DATABASE IF EXISTS phase0_probe" defaultdb
  # QoD 0.9.11 issues tenant-db CREATE DATABASE from `postgres`, hardcoded (Main.scala:391-392).
  evidence "maintenance database postgres is reachable (PG_ADMIN_DB_EXISTS)" \
    pg "SELECT current_database()" postgres
  if [ -n "${PHASE0_ADMIN_PASSWORD:-}" ]; then
    evidence "admin $admin attributes: rolname, rolcreatedb, rolcreaterole" \
      role_attrs "$admin" "$PHASE0_ADMIN_PASSWORD" "$admin"
    evidence "role qod attributes as seen by $admin: rolname, rolcreatedb, rolcreaterole" \
      role_attrs "$admin" "$PHASE0_ADMIN_PASSWORD" qod
  else
    note "admin checks skipped: PHASE0_ADMIN_PASSWORD not set"
  fi
}

q2() { echo "### Q2: TLS required on managed PostgreSQL" >>"$OUT"
  evidence "cleartext refused (expect failure)" pg "SELECT 1" defaultdb disable
  evidence "TLS session in use" pg "SELECT ssl, version, cipher FROM pg_stat_ssl WHERE pid = pg_backend_pid()" defaultdb require
}

q4() { echo "### Q4: DuckLake on OVH Object Storage, vhost vs path" >>"$OUT"
  local style
  for style in vhost path; do
    evidence "drop stale phase0_$style database" pg "DROP DATABASE IF EXISTS phase0_$style" defaultdb
    evidence "create phase0_$style database" pg "CREATE DATABASE phase0_$style" defaultdb
    if [ "$EV_RC" -ne 0 ]; then
      note "SKIPPED DuckLake test for URL_STYLE=$style: CREATE DATABASE phase0_$style failed (see above)"
      continue
    fi
    evidence "DuckLake write/delete/cleanup with URL_STYLE=$style" env STYLE="$style" \
      uv run --no-project --with "duckdb==$DUCKDB_PY_PIN" python3 - <<'PY'
import os, duckdb
e = os.environ; style = e["STYLE"]
con = duckdb.connect()
for ext in ("httpfs", "ducklake", "postgres"):
    con.execute(f"INSTALL {ext}; LOAD {ext};")
con.execute(f"""CREATE SECRET s3 (TYPE s3, KEY_ID '{e["QOD_S3_ACCESS_KEY_ID"]}',
  SECRET '{e["QOD_S3_SECRET_ACCESS_KEY"]}', REGION '{e["QOD_S3_REGION"]}',
  ENDPOINT '{e["QOD_S3_ENDPOINT"]}', URL_STYLE '{style}', USE_SSL true)""")
bucket = e["QOD_DUCKLAKE_DATA_PATH"].split("/")[2]
path = f"s3://{bucket}/phase0/{style}/"
con.execute(f"""ATTACH 'ducklake:postgres:host={e["QOD_PG_HOST"]} port={e["QOD_PG_PORT"]}
  dbname=phase0_{style} user={e["QOD_PG_USER"]} password={e["QOD_PG_PASSWORD"]} sslmode=require'
  AS lake (DATA_PATH '{path}')""")
con.execute("CREATE OR REPLACE TABLE lake.t AS SELECT range AS id FROM range(100000)")
for i in range(3):
    con.execute(f"DELETE FROM lake.t WHERE id % 3 = {i}")
    con.execute("INSERT INTO lake.t SELECT range FROM range(1000)")
count = lambda: con.execute(f"SELECT count(*) FROM glob('{path}**')").fetchone()[0]
before = count()
con.execute("CALL ducklake_expire_snapshots('lake', older_than => now())")
con.execute("CALL ducklake_cleanup_old_files('lake', cleanup_all => true)")
after = count()
print(f"style={style} rows={con.execute('SELECT count(*) FROM lake.t').fetchone()[0]} files_before={before} files_after={after}")
print("RESULT", "OK" if after < before else "CLEANUP_NO_OP")
PY
    evidence "drop phase0_$style database" pg "DROP DATABASE IF EXISTS phase0_$style" defaultdb
  done
}

q5() { echo "### Q5: connection ceiling" >>"$OUT"
  evidence "max_connections of this plan" pg "SHOW max_connections"
  evidence "connections by database (run after q3 created a 3-node pool)" \
    pg "SELECT datname, count(*) FROM pg_stat_activity WHERE usename = current_user GROUP BY 1 ORDER BY 1"
}

# EnvironmentFile= overrides Environment= (systemd.exec), so --setenv cannot replace
# QOD_PG_DBNAME: the transient manager reads a root-only copy with its own control plane db.
write_phase0_env() {
  ( umask 077
    { grep -v '^QOD_PG_DBNAME=' "$ENV_FILE" || true; } >"$PHASE0_ENV"
    printf 'QOD_PG_DBNAME=%s\n' "$PHASE0_CP_DB" >>"$PHASE0_ENV" )
  chmod 600 "$PHASE0_ENV"
}

start_transient_manager() {
  systemctl stop qod-phase0 2>/dev/null || true
  ! systemctl is-active --quiet qod-manager \
    || die "qod-manager is running: stop it first (sudo systemctl stop qod-manager), the transient manager uses the same ports"
  [ -s "${PROXY_TLS_CERT_CHAIN:-}" ] && [ -s "${PROXY_TLS_PRIVATE_KEY:-}" ] \
    || die "no certificate in /etc/qod/tls yet: run install.sh, wait for Caddy, then sudo systemctl start qod-cert-sync.service"
  mkdir -p /var/lib/qod-phase0 && chown qod:qod /var/lib/qod-phase0
  write_phase0_env
  evidence "transient manager control plane database (never the production one)" \
    grep -E '^QOD_PG_DBNAME=' "$PHASE0_ENV"
  QOD_Q3_STARTED=1
  evidence "start transient manager" systemd-run --unit qod-phase0 --uid qod --gid qod \
    --property EnvironmentFile="$PHASE0_ENV" \
    --setenv QOD_VERSION="$QOD_PIN" --setenv XDG_DATA_HOME=/var/lib/qod-phase0 \
    --setenv HOME=/var/lib/qod-phase0 --property KillMode=control-group \
    /usr/local/bin/qod start
  for _ in $(seq 1 90); do curl -fsS http://127.0.0.1:20900/ready >/dev/null 2>&1 && return 0; sleep 5; done
  note "Q3 ABORTED: transient manager not ready after 450s (journalctl -u qod-phase0)"
  die "transient manager not ready after 450s (journalctl -u qod-phase0)"
}

# q3_teardown: remove everything q3 created (v0.9.11 CLI: pool delete --force stops the nodes
# first, PoolSupervisor.scala deletePool; database delete takes the full tenant-db name and drops
# its PG database, PoolSupervisor.scala:1834-1880; tenant delete needs no pools left), then the
# transient control plane. Runs once, from main or from the EXIT trap.
q3_teardown() {
  QOD_Q3_STARTED=0
  echo "### Q3 teardown: transient objects and control plane removed" >>"$OUT"
  export QOD_MANAGER_URL=http://127.0.0.1:20900
  if curl -fsS http://127.0.0.1:20900/ready >/dev/null 2>&1; then
    evidence "teardown: pool delete" qod pool delete --tenant phase0 --db phase0_lake --pool bi --force
    evidence "teardown: tenant-db delete, managed prefix purged" \
      qod database delete --tenant phase0 --name phase0_lake --purge-managed-data
    evidence "teardown: tenant delete" qod tenant delete phase0
  else
    note "teardown: transient manager not reachable, QoD objects not deleted through the API"
  fi
  evidence "teardown: stop transient manager" systemctl stop qod-phase0
  evidence "teardown: drop tenant-db database if still present" pg "DROP DATABASE IF EXISTS phase0_lake WITH (FORCE)" defaultdb
  evidence "teardown: drop transient control plane" pg "DROP DATABASE IF EXISTS $PHASE0_CP_DB WITH (FORCE)" defaultdb
  evidence "teardown: nothing left (expect no rows)" \
    pg "SELECT datname FROM pg_database WHERE datname IN ('$PHASE0_CP_DB', 'phase0_lake')" defaultdb
  rm -f "$PHASE0_ENV"
  rm -rf /var/lib/qod-phase0
}

# One line per process of user qod except the manager: the PGSSLMODE it runs with.
node_sslmode() {
  local p found=0 args comm env_txt val mainpid
  mainpid="$(systemctl show -p MainPID --value qod-phase0 2>/dev/null || true)"
  for p in $(pgrep -u qod || true); do
    [ "$p" != "$mainpid" ] || continue
    args="$(tr '\0' ' ' <"/proc/$p/cmdline" 2>/dev/null || true)"
    case "$args" in *quack-on-demand-assembly*) continue ;; esac
    found=1
    comm="$(cat "/proc/$p/comm" 2>/dev/null || echo '?')"
    if env_txt="$(tr '\0' '\n' <"/proc/$p/environ" 2>/dev/null)"; then
      val="$(printf '%s\n' "$env_txt" | sed -n 's/^PGSSLMODE=//p' | head -n1)"
      echo "pid $p ($comm): PGSSLMODE=${val:-UNSET}"
    else
      echo "pid $p ($comm): PGSSLMODE=UNKNOWN (environ unreadable)"
    fi
  done
  [ "$found" = 1 ] || echo "no node process found"
}

q3() { echo "### Q3: PGSSLMODE reaches local-runtime nodes, node catalog sessions use TLS" >>"$OUT"
  start_transient_manager
  export QOD_MANAGER_URL=http://127.0.0.1:20900
  evidence "tenant create" qod tenant create phase0
  evidence "database create" qod database create --tenant phase0 --name lake --kind ducklake --managed-storage --encrypted \
    --init-sql "SET memory_limit='4GB'; SET threads=2; SET temp_directory='/fastdisk/duckdb-tmp';"
  evidence "pool create" qod pool create --tenant phase0 --db phase0_lake --pool bi --size 3 --dual 3
  sleep 90
  evidence "processes of the service user (identify the node process name)" ps -u qod -o pid,args
  evidence "PGSSLMODE per process of user qod except the manager" node_sslmode
  evidence "every qod session on the cluster is TLS" pg \
    "SELECT a.datname, s.ssl, count(*) FROM pg_stat_activity a JOIN pg_stat_ssl s USING (pid) WHERE a.usename = current_user GROUP BY 1,2 ORDER BY 1"
}

q6() { echo "### Q6: entry point" >>"$OUT"
  evidence "no local postgres process" bash -c 'pgrep -a postgres || echo "none"'
  evidence "manager unit command" systemctl show qod-phase0 -p ExecStart
  evidence "manager reaches managed PG (transient control plane and tenant-db)" \
    pg "SELECT datname FROM pg_database WHERE datname IN ('$PHASE0_CP_DB','phase0_lake')"
}

main() {
  [ "$#" -ge 1 ] || die "usage: spike.sh q0|q1|q2|q3|q4|q5|q6 ..."
  local q size
  printf '\n### Run %s on %s: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(hostname)" "$*" >>"$OUT"
  for q in "$@"; do
    size="$(wc -c <"$OUT")"
    "$q"
    leak_check "$size" "$q"
  done
  if [ "$QOD_Q3_STARTED" = 1 ]; then
    size="$(wc -c <"$OUT")"
    q3_teardown
    leak_check "$size" q3_teardown
  fi
  echo "evidence appended to $OUT"
}

[ "${SPIKE_SOURCE_ONLY:-0}" = 1 ] || main "$@"
