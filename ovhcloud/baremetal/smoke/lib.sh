#!/usr/bin/env bash
# Smoke test helpers. Sourced by smoke-test.sh on the operator workstation
# (macOS or Linux): no GNU-only flags here. Host-side code runs on Ubuntu 24.04.
# shellcheck disable=SC2034 # R_* variables and constants are read by the group files

FAILS="${FAILS:-0}"; ONLY="${ONLY:-}"; SKIP_DISRUPTIVE="${SKIP_DISRUPTIVE:-0}"
TUNNEL_PORT="${TUNNEL_PORT:-20901}"
# Fallback only: smoke-test.sh calls use_host_qod_version, which takes the host's release.
QOD_PIN="${QOD_PIN:-0.9.11}"
QOD=(uvx --quiet "qod@$QOD_PIN")
DEMO_TENANT=demo DEMO_DB=demo_tpch DEMO_POOL=bi DEMO_SCHEMA=tpch1
# Node process name; PHASE0.md Q3 records the real one. L4 skips when none is found.
NODE_PROCESS="${NODE_PROCESS:-duckdb}"

# check ID DESC CMD...: prints PASS or FAIL and counts failures. Always returns 0
# so a failing check never trips `set -e` in the runner; the count is in FAILS.
# The command runs with errexit off: it must test every step that matters.
# Output lines starting with "INFO " from a passing check are shown after its PASS line.
# A command that exits 77 means "cannot be verified here": the check prints SKIP with the last
# non-INFO output line as the reason and does not count as a failure. 77 collides with curl's
# CURLE_SSL_CACERT_BADFILE: a check whose last command is a bare curl must map its status explicitly.
check() {
  local id="$1" desc="$2" out rc; shift 2
  if out="$("$@" 2>&1)"; then
    echo "PASS $id $desc"
    grep '^INFO ' <<<"$out" || true
  else
    rc=$?
    if [ "$rc" -eq 77 ]; then
      echo "SKIP $id $desc: $(grep -v '^INFO ' <<<"$out" | tail -1)"
      grep '^INFO ' <<<"$out" || true
    else
      echo "FAIL $id $desc: $(tail -5 <<<"$out" | tr '\n' ' ')"
      FAILS=$((FAILS + 1))
    fi
  fi
  return 0
}
skip() { echo "SKIP $1 $2: $3"; }

selected() { # selected ID [disruptive]
  local id="$1" p
  if [ "${2:-}" = disruptive ] && [ "$SKIP_DISRUPTIVE" = 1 ]; then return 1; fi
  [ -z "$ONLY" ] && return 0
  for p in ${ONLY//,/ }; do [[ "$id" == "$p"* ]] && return 0; done
  return 1
}

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10)
host() { ssh "${SSH_OPTS[@]}" "$QOD_SMOKE_HOST" "$@"; }

# Keys the checks read; fetch_env fails with the list of those missing or empty.
REQUIRED_ENV="QOD_API_KEY QOD_ADMIN_USERNAME QOD_ADMIN_PASSWORD QOD_PG_DBNAME QOD_MANAGED_STORE_BUCKET"

# fetch_env: read the remote env file into R_<KEY> variables. The file is read
# over ssh into memory, never written to disk or put on any command line.
fetch_env() {
  local raw line k v
  raw="$(host sudo cat /etc/qod/qod.env)" || { echo "cannot read /etc/qod/qod.env over ssh" >&2; return 1; }
  while IFS= read -r line; do
    case "$line" in ''|'#'*) continue ;; esac
    k="${line%%=*}"; v="${line#*=}"
    [[ "$k" =~ ^[A-Z_][A-Z0-9_]*$ ]] || continue
    if [[ "$v" == \"*\" && ${#v} -ge 2 ]]; then v="${v:1:${#v}-2}"
    elif [[ "$v" == \'*\' && ${#v} -ge 2 ]]; then v="${v:1:${#v}-2}"; fi
    printf -v "R_$k" '%s' "$v"
  done <<<"$raw"
  local missing="" v n
  for v in $REQUIRED_ENV; do
    n="R_$v"
    [ -n "${!n:-}" ] || missing="$missing $v"
  done
  [ -z "$missing" ] || { echo "qod.env lacks required keys:$missing" >&2; return 1; }
}

# The tunnel pid lives in a file so a tunnel opened inside a check subshell survives
# and the runner's own EXIT trap (trap close_tunnel EXIT) can close it.
TUNNEL_PIDFILE="${TUNNEL_PIDFILE:-${TMPDIR:-/tmp}/qod-smoke-tunnel.$$}"
close_tunnel() {
  local pid
  if [ -f "$TUNNEL_PIDFILE" ]; then
    pid="$(cat "$TUNNEL_PIDFILE" 2>/dev/null || true)"
    [ -z "$pid" ] || kill "$pid" 2>/dev/null || true
    rm -f "$TUNNEL_PIDFILE"
  fi
  return 0
}
open_tunnel() {
  local pid i
  close_tunnel
  ssh "${SSH_OPTS[@]}" -o ExitOnForwardFailure=yes -o ServerAliveInterval=15 -N \
    -L "$TUNNEL_PORT:127.0.0.1:20900" "$QOD_SMOKE_HOST" </dev/null >/dev/null 2>&1 &
  pid=$!
  echo "$pid" >"$TUNNEL_PIDFILE"
  for i in 1 2 3 4 5 6 7 8 9 10; do
    kill -0 "$pid" 2>/dev/null || { echo "ssh tunnel exited" >&2; return 1; }
    nc -z 127.0.0.1 "$TUNNEL_PORT" 2>/dev/null && return 0
    sleep 1
  done
  echo "tunnel to 127.0.0.1:$TUNNEL_PORT did not come up" >&2; return 1
}

# use_host_qod_version: run the qod CLI release the host's qod-manager runs. install.sh writes it
# as Environment=QOD_VERSION=... in the 10-version.conf drop-in; `systemctl show -p Environment`
# prints unit Environment= values only (never EnvironmentFile= contents), so no secret travels.
# Falls back to QOD_PIN above when the host cannot tell.
use_host_qod_version() {
  local out v
  out="$(host "systemctl show -p Environment --value qod-manager; cat /etc/systemd/system/qod-manager.service.d/10-version.conf" 2>/dev/null || true)"
  v="$(tr ' ' '\n' <<<"$out" | sed -n 's/^\(Environment=\)\{0,1\}QOD_VERSION=//p' | head -1)"
  if [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-?[A-Za-z0-9.]+)?$ ]]; then
    QOD_PIN="$v"; echo "qod CLI $QOD_PIN (QOD_VERSION of the host's qod-manager)"
  else
    echo "WARN cannot read QOD_VERSION from the host's qod-manager: using qod CLI $QOD_PIN"
  fi
  QOD=(uvx --quiet "qod@$QOD_PIN")
}

# Secrets go in bash prefix assignments, never through `env VAR=secret` (that puts them in env's argv).
mgmt() { QOD_MANAGER_URL="http://127.0.0.1:$TUNNEL_PORT" QOD_API_KEY="$R_QOD_API_KEY" "${QOD[@]}" "$@"; }

sql_as() { # sql_as USER PASSWORD_VAR SQL [qod sql options]
  local pw="${!2}" user="$1" stmt="$3"; shift 3
  QOD_HOST="$QOD_SMOKE_DOMAIN" QOD_PORT=31338 QOD_TLS=true QOD_TLS_VERIFY=true \
      QOD_TENANT="$DEMO_TENANT" QOD_POOL="$DEMO_POOL" QOD_USER="$user" QOD_PASSWORD="$pw" \
      "${QOD[@]}" sql "$stmt" "$@"
}

sql_admin() { # sql_admin SQL [qod sql options]
  local stmt="$1"; shift
  QOD_HOST="$QOD_SMOKE_DOMAIN" QOD_PORT=31338 QOD_TLS=true QOD_TLS_VERIFY=true \
      QOD_TENANT="$DEMO_TENANT" QOD_POOL="$DEMO_POOL" QOD_USER="$R_QOD_ADMIN_USERNAME" \
      QOD_PASSWORD="$R_QOD_ADMIN_PASSWORD" QOD_SUPERUSER=true "${QOD[@]}" sql "$stmt" "$@"
}

first_int() { grep -oE '[0-9]+' | head -1; }

wait_until() { # wait_until SECONDS CMD...
  local deadline=$(( $(date +%s) + $1 )); shift
  until "$@" >/dev/null 2>&1; do
    [ "$(date +%s)" -gt "$deadline" ] && return 1
    sleep "${WAIT_STEP:-5}"
  done
}
