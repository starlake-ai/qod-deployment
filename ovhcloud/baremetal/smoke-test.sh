#!/usr/bin/env bash
# Runs every automatable check of spec section 9 against the live instance.
#   QOD_SMOKE_HOST=ubuntu@qod.example.com QOD_SMOKE_DOMAIN=qod.example.com \
#     ./smoke-test.sh [--only L,X3,...] [--skip-disruptive]
# Prints PASS/FAIL/SKIP per check; exit code = number of failures (max 125).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
: "${QOD_SMOKE_HOST:?set QOD_SMOKE_HOST (ssh target)}"
: "${QOD_SMOKE_DOMAIN:?set QOD_SMOKE_DOMAIN}"
ONLY="" SKIP_DISRUPTIVE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --only) [ $# -ge 2 ] || { echo "--only needs a value" >&2; exit 2; }; ONLY="$2"; shift 2 ;;
    --skip-disruptive) SKIP_DISRUPTIVE=1; shift ;;
    *) echo "unknown argument $1" >&2; exit 2 ;;
  esac
done
for t in ssh uvx curl openssl nc jq; do command -v "$t" >/dev/null || { echo "missing $t" >&2; exit 2; }; done

# shellcheck source=smoke/lib.sh
. "$HERE/smoke/lib.sh"
for g in lifecycle state security clients data observability perf; do
  # shellcheck disable=SC1090
  . "$HERE/smoke/$g.sh"
done

trap close_tunnel EXIT
fetch_env
use_host_qod_version
open_tunnel
group_state
group_security
group_clients
group_data
group_observability
group_perf
group_lifecycle      # last: restarts and reboots
echo "smoke-test: $FAILS failed"
exit $(( FAILS > 125 ? 125 : FAILS ))
