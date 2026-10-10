#!/usr/bin/env bash
# Smoke test helpers. Sourced by smoke-test.sh on the operator workstation
# (macOS or Linux): no GNU-only flags here. Host-side code runs on Ubuntu 24.04.
# shellcheck disable=SC2034 # R_* variables and constants are read by the group files

FAILS="${FAILS:-0}"; ONLY="${ONLY:-}"; SKIP_DISRUPTIVE="${SKIP_DISRUPTIVE:-0}"
TUNNEL_PORT="${TUNNEL_PORT:-20901}"
QOD_PIN="${QOD_PIN:-0.9.11}"
QOD=(uvx --quiet "qod@$QOD_PIN")
DEMO_TENANT=demo DEMO_DB=demo_tpch DEMO_POOL=bi DEMO_SCHEMA=tpch1
# Node process name; PHASE0.md Q3 records the real one. L4 skips when none is found.
NODE_PROCESS="${NODE_PROCESS:-duckdb}"

# check ID DESC CMD...: prints PASS or FAIL and counts failures. Always returns 0
# so a failing check never trips `set -e` in the runner; the count is in FAILS.
# The command runs with errexit off: it must test every step that matters.
check() {
  local id="$1" desc="$2" out; shift 2
  if out="$("$@" 2>&1)"; then
    echo "PASS $id $desc"
  else
    echo "FAIL $id $desc: $(tail -5 <<<"$out" | tr '\n' ' ')"
    FAILS=$((FAILS + 1))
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

host() { ssh -o BatchMode=yes "$QOD_SMOKE_HOST" "$@"; }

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
  [ -n "${R_QOD_API_KEY:-}" ] && [ -n "${R_QOD_ADMIN_PASSWORD:-}" ] \
    || { echo "qod.env lacks QOD_API_KEY or QOD_ADMIN_PASSWORD" >&2; return 1; }
}

close_tunnel() { pkill -f "ssh .*-L $TUNNEL_PORT:127.0.0.1:20900" || true; }
open_tunnel() {
  close_tunnel
  ssh -o BatchMode=yes -o ExitOnForwardFailure=yes -f -N -L "$TUNNEL_PORT:127.0.0.1:20900" "$QOD_SMOKE_HOST"
  trap close_tunnel EXIT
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
