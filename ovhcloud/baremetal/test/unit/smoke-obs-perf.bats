load helpers
setup() {
  setup_common
  . "$BM/smoke/lib.sh"; . "$BM/smoke/state.sh"; . "$BM/smoke/clients.sh"
  . "$BM/smoke/observability.sh"; . "$BM/smoke/perf.sh"
  QOD_SMOKE_HOST=u@h QOD_SMOKE_DOMAIN=qod.test TUNNEL_PORT=1 HERE="$BM"
  R_QOD_API_KEY=API-KEY-SECRET R_QOD_ADMIN_USERNAME=admin R_QOD_ADMIN_PASSWORD='adm-S3cr3t'
  export WAIT_STEP=0
  FAILS=0 ONLY=""
  : >"$CALLS.stdin"; : >"$CALLS.env"
  cat >"$TMP/bin/uvx" <<'EOS'
#!/usr/bin/env bash
echo "uvx $*" >>"$CALLS"
EOS
  chmod +x "$TMP/bin/uvx"
  # ssh stub: answers by the remote command line; stdin (the host script) is kept for inspection.
  cat >"$TMP/bin/ssh" <<'EOS'
#!/usr/bin/env bash
echo "ssh $*" >>"$CALLS"
cat >>"$CALLS.stdin"
case "$*" in
  *"up%7B"*) if [ -n "${PROM_UP:-}" ]; then echo "$PROM_UP"; else echo '{"data":{"result":[{"value":[1,"1"]}]}}'; fi ;;
  *statements_total*) echo '{"data":{"result":[{"value":[1,"5"]}]}}' ;;
  *"uid/qod-single"*) if [ -n "${DASH:-}" ]; then echo "$DASH"; else echo '{"dashboard":{"uid":"qod-single","title":"QoD - Single Node"}}'; fi ;;
  *"prometheus-local/health"*) if [ -n "${HEALTH:-}" ]; then echo "$HEALTH"; else echo '{"status":"OK"}'; fi ;;
  *"uid/prometheus-local"*) echo '{"uid":"prometheus-local","type":"prometheus"}' ;;
  *) exit 1 ;;
esac
EOS
  chmod +x "$TMP/bin/ssh"
}
teardown() { teardown_common; }

@test "O1 passes with the target up, a statements series and the dashboard and datasource present" {
  run check O1 "o1" o1_prometheus_grafana
  [[ "$output" == PASS* ]]
}

@test "O1 reads the Grafana password on the host and hands it to curl on stdin" {
  run check O1 "o1" o1_prometheus_grafana
  grep -q "grafana-qod.env" "$CALLS.stdin"
  grep -q "curl .* -K - " "$CALLS.stdin"
  ! grep -qE "adm-S3cr3t|API-KEY-SECRET" "$CALLS"
  # nothing in any ssh argv looks like a credential or an inline curl -u
  ! grep -E "ssh .*(-u |--user|admin:)" "$CALLS"
}

@test "O1 fails when the Prometheus target is down" {
  PROM_UP='{"data":{"result":[{"value":[1,"0"]}]}}' run check O1 "o1" o1_prometheus_grafana
  [[ "$output" == FAIL*"not up"* ]]
}

@test "O1 fails when the dashboard has another title" {
  DASH='{"dashboard":{"uid":"qod-single","title":"Other"}}' run check O1 "o1" o1_prometheus_grafana
  [[ "$output" == FAIL*"not provisioned"* ]]
}

@test "O1 fails when the datasource health is not OK" {
  HEALTH='{"status":"ERROR"}' run check O1 "o1" o1_prometheus_grafana
  [[ "$output" == FAIL*"not healthy"* ]]
}

@test "grafana_get refuses a path that could inject shell" {
  run grafana_get "/api/x';id;'"
  [ "$status" -ne 0 ]
}

# ---- P1 ----
lt_sample() { # lt_sample FAILED OK
  printf 'Load test: 24 workers x 50 iterations (+5 warmup) against grpc+tls://qod.test:31338 as admin -> demo/bi (system realm)\n\n--- Results ---\nWall time:        1000 ms (1.00 s)\nQueries OK:       %s\nQueries failed:   %s\nThroughput:       %s qps (overall)\nLatency  min:    1.0 ms\n         p50:    5.0 ms\n         p95:    12.3 ms\n         p99:    20.0 ms\n' "$2" "$1" "1200.0"
}

prep_p1() { # prep_p1 FAILED OK [EXTRA_LINE]
  printf 'print("load tester")\n' >"$TMP/lt.py"
  LOADTEST_SHA256="$(sha256_of "$TMP/lt.py")"
  { lt_sample "$1" "$2"; [ -z "${3:-}" ] || echo "$3"; } >"$TMP/lt.out"
  cat >"$TMP/bin/curl" <<'EOS'
#!/usr/bin/env bash
echo "curl $*" >>"$CALLS"
out=""; prev=""; for a in "$@"; do [ "$prev" = -o ] && out="$a"; prev="$a"; done
cat "$TMP/lt.py" >"$out"
EOS
  cat >"$TMP/bin/uv" <<'EOS'
#!/usr/bin/env bash
echo "uv $*" >>"$CALLS"
echo "LT_PASSWORD=${LT_PASSWORD:+set}" >>"$CALLS.env"
cat "$TMP/lt.out"
EOS
  chmod +x "$TMP/bin/curl" "$TMP/bin/uv"
  export TMP CALLS P1_RESULTS_DIR="$TMP/results"
}

@test "lt parsers read the tester output and return nothing when a line is absent" {
  out="$(lt_sample 0 1200)"
  [ "$(lt_ok "$out")" = 1200 ]
  [ "$(lt_failed "$out")" = 0 ]
  [ "$(lt_qps "$out")" = 1200.0 ]
  [ "$(lt_p95 "$out")" = 12.3 ]
  [ -z "$(lt_failed "no results here")" ]
}

@test "P1 passes, saves the raw output and keeps the password off argv" {
  prep_p1 0 1200
  run check P1 "p1" p1_loadtest
  [[ "$output" == PASS* ]]
  [[ "$output" == *"p95 12.3 ms"* ]]
  f="$(ls "$TMP"/results/perf-*.txt)"
  grep -q "Queries failed:   0" "$f"
  grep -q "loadtest-sha256=$LOADTEST_SHA256" "$f"
  grep -q "server=" "$f"
  [[ "$(basename "$f")" =~ ^perf-[0-9]{8}T[0-9]{6}Z\.txt$ ]]
  grep -q -- "--workers 24 --iterations 50" "$CALLS"
  ! grep -q "adm-S3cr3t" "$CALLS" "$f"
  grep -q "LT_PASSWORD=set" "$CALLS.env"
  ! grep -qE "^env | env LT_" "$CALLS"
}

@test "P1 fails with any failed query but still saves the raw output" {
  prep_p1 3 1197
  run check P1 "p1" p1_loadtest
  [[ "$output" == FAIL*"3 failed queries"* ]]
  ls "$TMP"/results/perf-*.txt
}

@test "P1 fails when fewer queries ran than 24 x 50, even with zero failures" {
  prep_p1 0 10
  run check P1 "p1" p1_loadtest
  [[ "$output" == FAIL*"expected 1200"* ]]
}

@test "P1 fails when the tester printed no result block" {
  prep_p1 0 1200
  echo "Traceback: boom" >"$TMP/lt.out"
  run check P1 "p1" p1_loadtest
  [[ "$output" == FAIL*"no 'Queries failed' line"* ]]
}

@test "P1 refuses a downloaded tester whose sha256 differs from the pin and never runs it" {
  prep_p1 0 1200
  LOADTEST_SHA256=deadbeef
  run check P1 "p1" p1_loadtest
  [[ "$output" == FAIL*"sha256"* ]]
  ! grep -q "^uv " "$CALLS"
}

@test "P1 redacts the password if the tester echoes it" {
  prep_p1 0 1200 "oops adm-S3cr3t leaked"
  run check P1 "p1" p1_loadtest
  ! grep -q "adm-S3cr3t" "$TMP"/results/perf-*.txt
  grep -q "oops \*\*\* leaked" "$TMP"/results/perf-*.txt
}

@test "the pinned load tester sha256 and URL are for v0.9.11" {
  [[ "$LOADTEST_URL" == */v0.9.11/scripts/bench/tpch-load-test/tpch-load-test.py ]]
  [[ "$LOADTEST_SHA256" =~ ^[0-9a-f]{64}$ ]]
}

@test "P1 fails before any download when the host runs another qod version than the pinned load tester" {
  prep_p1 0 1200
  QOD_PIN=0.9.12
  run check P1 "p1" p1_loadtest
  [[ "$output" == FAIL*"0.9.12"*"LOADTEST_"* ]]
  ! grep -q "^curl " "$CALLS"
  ! grep -q "^uv " "$CALLS"
}

@test "the load tester URL is derived from its pinned QoD version" {
  [ "$LOADTEST_QOD_VERSION" = 0.9.11 ]
  [[ "$LOADTEST_URL" == */v$LOADTEST_QOD_VERSION/* ]]
}
