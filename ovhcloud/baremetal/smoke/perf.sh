#!/usr/bin/env bash
# Section 9, "Performance sanity": 24 workers x 50 iterations, zero errors. Needs clients.sh
# (sha256_of, ADBC_VERSION, PYARROW_VERSION) sourced first; smoke-test.sh does.
# v0.9.11 load tester (scripts/bench/tpch-load-test/tpch-load-test.py): LT_URL, LT_USER, LT_PASSWORD,
# LT_TENANT, LT_POOL, LT_SUPERUSER, LT_INSECURE, LT_SCHEMA read at :290-336; --workers/--iterations are
# per worker (iterations = queries per worker, :297-301); results lines "Queries OK:", "Queries failed:",
# "Throughput: N qps", "p95: N ms" (:479-487); exit code 2 when any query failed (:497). The
# password is never printed (the header prints url and user only, :454-457).
# Pinned with its sha256: an upgrade bumps LOADTEST_QOD_VERSION and LOADTEST_SHA256 together
# (README, Upgrading QoD). P1 fails when the host runs another release.
LOADTEST_QOD_VERSION="0.9.11"
LOADTEST_URL="https://raw.githubusercontent.com/starlake-ai/quack-on-demand/v$LOADTEST_QOD_VERSION/scripts/bench/tpch-load-test/tpch-load-test.py"
# sha256 of that file at tag v0.9.11, downloaded and compared with `git show v0.9.11:<path>` on 2026-10-10.
LOADTEST_SHA256="d26a3e8e97bfd3136581e61a8e57b6574f4aa6383ec1de8f3a06fe46e632b6d7"
P1_WORKERS=24 P1_ITERATIONS=50

# lt_ok / lt_failed / lt_qps / lt_p95 OUTPUT: one field of the tester output, empty when absent.
lt_ok()     { sed -n 's/^Queries OK: *\([0-9][0-9]*\) *$/\1/p' <<<"$1" | head -1; }
lt_failed() { sed -n 's/^Queries failed: *\([0-9][0-9]*\) *$/\1/p' <<<"$1" | head -1; }
lt_qps()    { sed -n 's/^Throughput: *\([0-9][0-9.]*\) qps.*$/\1/p' <<<"$1" | head -1; }
lt_p95()    { sed -n 's/^ *p95: *\([0-9][0-9.]*\) ms.*$/\1/p' <<<"$1" | head -1; }

# P1_DIR is a global: the EXIT trap reads it (bash 3.2 unsets locals before the trap runs).
P1_DIR=""
p1_cleanup() { [ -z "$P1_DIR" ] || rm -rf "$P1_DIR"; return 0; }

p1_loadtest() {
  local out rc=0 failed ok qps p95 stamp file expected model
  P1_DIR="$(mktemp -d)" || { echo "mktemp failed"; return 1; }
  trap 'p1_cleanup' EXIT
  [ "$QOD_PIN" = "$LOADTEST_QOD_VERSION" ] || {
    echo "host runs qod $QOD_PIN but the pinned load tester is for $LOADTEST_QOD_VERSION: update LOADTEST_QOD_VERSION and LOADTEST_SHA256 in smoke/perf.sh (README, Upgrading QoD)"
    return 1; }
  command -v uv >/dev/null 2>&1 || { echo "needs 'uv' on this workstation"; return 1; }
  [ -n "${R_QOD_ADMIN_PASSWORD:-}" ] || { echo "QOD_ADMIN_PASSWORD missing from qod.env"; return 1; }
  curl -fsSL -o "$P1_DIR/tpch-load-test.py" "$LOADTEST_URL" || { echo "cannot download the pinned load tester"; return 1; }
  [ "$(sha256_of "$P1_DIR/tpch-load-test.py")" = "$LOADTEST_SHA256" ] \
    || { echo "load tester sha256 does not match the pin for v$LOADTEST_QOD_VERSION"; return 1; }
  model="$(host_script <<'EOF2' 2>/dev/null | tr -d '\r' | tr '\n' ';' || true
echo "product=$(dmidecode -s system-product-name 2>/dev/null | head -1 || true)"
echo "cpu=$(lscpu 2>/dev/null | sed -n 's/^Model name: *//p' | head -1)"
EOF2
)"
  [ -n "$model" ] || model="unknown"
  # The password travels only as a bash prefix assignment (environment of uv), never in argv.
  out="$(LT_URL="grpc+tls://$QOD_SMOKE_DOMAIN:31338" LT_USER="$R_QOD_ADMIN_USERNAME" LT_PASSWORD="$R_QOD_ADMIN_PASSWORD" \
        LT_TENANT="$DEMO_TENANT" LT_POOL="$DEMO_POOL" LT_SUPERUSER=true LT_INSECURE=false LT_SCHEMA="$DEMO_SCHEMA" \
        uv run --quiet --no-project --with "adbc-driver-flightsql==${ADBC_VERSION:-1.12.0}" --with "pyarrow==${PYARROW_VERSION:-26.0.0}" \
        python3 "$P1_DIR/tpch-load-test.py" --workers "$P1_WORKERS" --iterations "$P1_ITERATIONS" 2>&1)" || rc=$?
  out="${out//"$R_QOD_ADMIN_PASSWORD"/***}"
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  file="${P1_RESULTS_DIR:-$HERE/results}/perf-$stamp.txt"
  mkdir -p "$(dirname "$file")" || { echo "cannot create the results directory"; return 1; }
  { echo "# $(date -u +%FT%TZ) host=$QOD_SMOKE_DOMAIN qod=$QOD_PIN loadtest-sha256=$LOADTEST_SHA256 exit=$rc server=$model"
    printf '%s\n' "$out"; } >"$file" || { echo "cannot write $file"; return 1; }
  echo "INFO raw output saved to $file"
  ok="$(lt_ok "$out")"; failed="$(lt_failed "$out")"; qps="$(lt_qps "$out")"; p95="$(lt_p95 "$out")"
  expected=$(( P1_WORKERS * P1_ITERATIONS ))
  [ -n "$failed" ] || { echo "no 'Queries failed' line in the load tester output (exit $rc): $(tail -3 <<<"$out" | tr '\n' ' ')"; return 1; }
  [ "$failed" = 0 ] || { echo "load test had $failed failed queries (see $file)"; return 1; }
  [ "$ok" = "$expected" ] || { echo "load test completed '$ok' queries, expected $expected"; return 1; }
  [ -n "$qps" ] && [ -n "$p95" ] || { echo "no throughput or p95 in the output"; return 1; }
  echo "INFO throughput $qps qps, p95 $p95 ms, $ok queries, 0 failed"
}

group_perf() {
  if selected P1; then check P1 "tpch-load-test 24 x 50 with zero errors" p1_loadtest; fi
}
