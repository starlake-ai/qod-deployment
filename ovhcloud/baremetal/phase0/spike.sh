#!/usr/bin/env bash
# Phase 0 spike (spec section 8). Run ON the bare metal host as root, after the
# OVHcloud resources exist and /etc/qod/qod.env is filled. Appends evidence
# (command + output, secrets redacted) to PHASE0.md next to this script.
#
#   sudo ./spike.sh q0 q1 q2 q4 q5     # host-only questions
#   sudo ./spike.sh q3 q6              # need a transient manager (started here)
# Q7 runs from a laptop: see PHASE0.md.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$HERE/../PHASE0.md"
ENV_FILE="${ENV_FILE:-/etc/qod/qod.env}"
QOD_PIN="0.9.11"
DUCKDB_PY_PIN="1.5.6"

# shellcheck source=../lib/common.sh
. "$HERE/../lib/common.sh"
load_env_file "$ENV_FILE"

redact() {
  local line k v
  while IFS= read -r line; do
    for k in QOD_PG_PASSWORD QOD_S3_SECRET_ACCESS_KEY QOD_MANAGED_STORE_SECRET_ACCESS_KEY \
             QOD_ADMIN_PASSWORD QOD_API_KEY QOD_SESSION_JWT_SECRET; do
      v="${!k:-}"
      [ -n "$v" ] && line="${line//"$v"/<redacted:$k>}"
    done
    printf '%s\n' "$line"
  done
}

evidence() { # evidence "<title>" cmd...
  local title="$1"; shift
  {
    printf '\n#### %s\n\n```\n$ %s\n' "$title" "$*"
    "$@" 2>&1 || printf '[exit %s]\n' "$?"
    printf '```\n'
  } | redact >>"$OUT"
}

pg() { PGPASSWORD="$QOD_PG_PASSWORD" psql "host=$QOD_PG_HOST port=$QOD_PG_PORT user=$QOD_PG_USER dbname=${2:-defaultdb} sslmode=${3:-require}" -XAtc "$1"; }

q0() { echo "### Q0 (added): vRack reachability" >>"$OUT"
  evidence "private hostname resolves" getent ahostsv4 "$QOD_PG_HOST"
  evidence "pg_isready over vRack" pg_isready -h "$QOD_PG_HOST" -p "$QOD_PG_PORT" -t 5
}

q1() { echo "### Q1: CREATEDB for avnadmin and a dedicated qod role" >>"$OUT"
  evidence "current user attributes" pg "SELECT rolname, rolcreatedb, rolcreaterole FROM pg_roles WHERE rolname = current_user"
  evidence "qod role has CREATEDB" pg "SELECT rolname, rolcreatedb FROM pg_roles WHERE rolname = 'qod'"
  evidence "qod role can create a database" pg "CREATE DATABASE phase0_probe" defaultdb
  evidence "cleanup" pg "DROP DATABASE IF EXISTS phase0_probe" defaultdb
}

q2() { echo "### Q2: TLS required on managed PostgreSQL" >>"$OUT"
  evidence "cleartext refused (expect failure)" pg "SELECT 1" defaultdb disable
  evidence "TLS session in use" pg "SELECT ssl, version, cipher FROM pg_stat_ssl WHERE pid = pg_backend_pid()" defaultdb require
}

q4() { echo "### Q4: DuckLake on OVH Object Storage, vhost vs path" >>"$OUT"
  local style
  for style in vhost path; do
    pg "DROP DATABASE IF EXISTS phase0_$style" defaultdb >/dev/null
    pg "CREATE DATABASE phase0_$style" defaultdb >/dev/null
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
  done
}

q5() { echo "### Q5: connection ceiling" >>"$OUT"
  evidence "max_connections of this plan" pg "SHOW max_connections"
  evidence "connections by database (run after q3 created a 3-node pool)" \
    pg "SELECT datname, count(*) FROM pg_stat_activity WHERE usename = current_user GROUP BY 1 ORDER BY 1"
}

start_transient_manager() {
  systemctl stop qod-phase0 2>/dev/null || true
  mkdir -p /var/lib/qod-phase0 && chown qod:qod /var/lib/qod-phase0
  systemd-run --unit qod-phase0 --uid qod --gid qod \
    --property EnvironmentFile="$ENV_FILE" \
    --setenv QOD_VERSION="$QOD_PIN" --setenv XDG_DATA_HOME=/var/lib/qod-phase0 \
    --setenv HOME=/var/lib/qod-phase0 --property KillMode=control-group \
    /usr/local/bin/qod start
  for _ in $(seq 1 90); do curl -fsS http://127.0.0.1:20900/ready >/dev/null 2>&1 && return 0; sleep 5; done
  die "transient manager not ready after 450s (journalctl -u qod-phase0)"
}

q3() { echo "### Q3: PGSSLMODE reaches local-runtime nodes, node catalog sessions use TLS" >>"$OUT"
  start_transient_manager
  export QOD_MANAGER_URL=http://127.0.0.1:20900
  qod tenant create phase0 || true
  qod database create --tenant phase0 --name lake --kind ducklake --managed-storage --encrypted \
    --init-sql "SET memory_limit='4GB'; SET threads=2; SET temp_directory='/fastdisk/duckdb-tmp';" || true
  qod pool create --tenant phase0 --db phase0_lake --pool bi --size 3 --dual 3 || true
  sleep 90
  evidence "processes of the service user (identify the node process name)" ps -u qod -o pid,args
  evidence "PGSSLMODE in node environments" bash -c \
    'for p in $(pgrep -u qod -x duckdb || true); do tr "\0" "\n" </proc/$p/environ | grep -E "^PGSSLMODE=" | sed "s/^/pid $p: /"; done'
  evidence "every qod session on the cluster is TLS" pg \
    "SELECT a.datname, s.ssl, count(*) FROM pg_stat_activity a JOIN pg_stat_ssl s USING (pid) WHERE a.usename = current_user GROUP BY 1,2 ORDER BY 1"
}

q6() { echo "### Q6: entry point" >>"$OUT"
  evidence "no local postgres process" bash -c 'pgrep -a postgres || echo "none"'
  evidence "manager unit command" systemctl show qod-phase0 -p ExecStart
  evidence "manager reaches managed PG" pg "SELECT datname FROM pg_database WHERE datname IN ('qod','phase0_lake')"
}

[ "$#" -ge 1 ] || die "usage: spike.sh q0|q1|q2|q3|q4|q5|q6 ..."
for q in "$@"; do "$q"; done
echo "evidence appended to $OUT"
