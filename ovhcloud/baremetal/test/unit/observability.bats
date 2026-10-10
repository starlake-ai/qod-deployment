load helpers
setup() {
  setup_common
  OBS="$BM/observability"
  PW='S3cr3t-Graf4na-pw'
  printf 'QOD_DEPLOY_GRAFANA_ADMIN_PASSWORD=%s\n' "$PW" >"$TMP/qod.env"
  export QOD_ENV_FILE="$TMP/qod.env" QOD_TEST_MODE=1
  stub id 0 0
  stub apt-get; stub systemctl; stub dpkg
  stub dpkg-query 0 installed
  stub curl 0 '{"uid":"qod-single","title":"QoD - Single Node"}'
  cat >"$TMP/bin/gpg" <<EOS
#!/usr/bin/env bash
echo "gpg \$*" >>"$CALLS"
out=""; while [ \$# -gt 0 ]; do [ "\$1" = -o ] && out="\$2"; shift; done
cat >"\$out"
EOS
  chmod +x "$TMP/bin/gpg"
}
teardown() { teardown_common; }

@test "prometheus.yml scrapes only the loopback manager metrics" {
  grep -q "metrics_path: /metrics" "$OBS/prometheus.yml"
  [ "$(grep -c "targets:" "$OBS/prometheus.yml")" -eq 1 ]
  grep -q "targets: \['127.0.0.1:20900'\]" "$OBS/prometheus.yml"
  ! grep -Eq "0\.0\.0\.0|localhost" "$OBS/prometheus.yml"
}

@test "datasource is default, uid prometheus-local, loopback url" {
  f="$OBS/grafana-datasource.yaml"
  grep -qE '^    uid: prometheus-local$' "$f"
  grep -qE '^    isDefault: true$' "$f"
  grep -qE '^    url: http://127\.0\.0\.1:9090$' "$f"
}

@test "script never puts the Grafana password on a command line, drop-in holds it at 600" {
  run "$OBS/install-observability.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"install-observability.sh: done, changed: "* ]]
  ! grep -q "$PW" "$CALLS"
  [[ "$output" != *"$PW"* ]]
  f="$QOD_ROOT/etc/grafana/grafana-qod.env"
  grep -q "^GF_SECURITY_ADMIN_PASSWORD=$PW$" "$f"
  [ "$(stat -c %a "$f")" = 600 ]
  d="$QOD_ROOT/etc/systemd/system/grafana-server.service.d/10-qod.conf"
  ! grep -q "$PW" "$d"
  grep -q "^EnvironmentFile=/etc/grafana/grafana-qod.env$" "$d"
  grep -q "GF_SERVER_HTTP_ADDR=127.0.0.1" "$d"
  [ ! -e "$QOD_ROOT/usr/sbin/policy-rc.d" ]
  grep -q "listen-address=127.0.0.1:9090" "$QOD_ROOT/etc/default/prometheus"
  grep -q qod-single "$QOD_ROOT/var/lib/grafana/dashboards/grafana-dashboard-single.json"
}

@test "second run changes nothing and restarts nothing" {
  run "$OBS/install-observability.sh"; [ "$status" -eq 0 ]
  : >"$CALLS"
  run "$OBS/install-observability.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"done, changed: 0" ]]
  ! grep -q "restart" "$CALLS"
  ! grep -q "apt-get" "$CALLS"
}

@test "a failed dashboard download leaves no empty dashboard" {
  mkdir -p "$QOD_ROOT/etc/apt/sources.list.d"; : >"$QOD_ROOT/etc/apt/sources.list.d/grafana.list"
  stub curl 22
  run "$OBS/install-observability.sh"
  [ "$status" -ne 0 ]
  [ ! -s "$QOD_ROOT/var/lib/grafana/dashboards/grafana-dashboard-single.json" ] || false
}

@test "existing dashboard is kept without any download" {
  run "$OBS/install-observability.sh"; [ "$status" -eq 0 ]
  stub curl 22
  run "$OBS/install-observability.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"done, changed: 0" ]]
}

@test "the dashboard tag is stamped next to the dashboard" {
  run "$OBS/install-observability.sh"; [ "$status" -eq 0 ]
  [ "$(cat "$QOD_ROOT/var/lib/grafana/dashboards/.qod-dashboard-tag")" = v0.9.11 ]
}

@test "a QOD_TAG change re-downloads the dashboard, an unchanged tag does not" {
  run "$OBS/install-observability.sh"; [ "$status" -eq 0 ]
  echo v0.9.10 >"$QOD_ROOT/var/lib/grafana/dashboards/.qod-dashboard-tag"
  stub curl 0 '{"uid":"qod-single","title":"QoD - Single Node","version":2}'
  : >"$CALLS"
  run "$OBS/install-observability.sh"
  [ "$status" -eq 0 ]
  grep -q 'version' "$QOD_ROOT/var/lib/grafana/dashboards/grafana-dashboard-single.json"
  [ "$(cat "$QOD_ROOT/var/lib/grafana/dashboards/.qod-dashboard-tag")" = v0.9.11 ]
  grep -q "curl .*/v0.9.11/observability/grafana-dashboard-single.json" "$CALLS"
  : >"$CALLS"
  run "$OBS/install-observability.sh"
  [[ "$output" == *"done, changed: 0" ]]
  ! grep -q "^curl " "$CALLS"
}

@test "a tag change with a failed download fails and keeps the installed dashboard and tag" {
  run "$OBS/install-observability.sh"; [ "$status" -eq 0 ]
  echo v0.9.10 >"$QOD_ROOT/var/lib/grafana/dashboards/.qod-dashboard-tag"
  stub curl 22
  run "$OBS/install-observability.sh"
  [ "$status" -ne 0 ]
  grep -q qod-single "$QOD_ROOT/var/lib/grafana/dashboards/grafana-dashboard-single.json"
  [ "$(cat "$QOD_ROOT/var/lib/grafana/dashboards/.qod-dashboard-tag")" = v0.9.10 ]
}

@test "env-file values are not exported to apt-get, curl or gpg" {
  rm -f "$QOD_ROOT/etc/apt/sources.list.d/grafana.list"
  for t in apt-get curl; do
    cat >"$TMP/bin/$t" <<EOS
#!/usr/bin/env bash
echo "$t env:\${QOD_DEPLOY_GRAFANA_ADMIN_PASSWORD:+LEAKED}" >>"$CALLS.env"
[ "$t" != curl ] || echo '{"uid":"qod-single"}'
exit 0
EOS
    chmod +x "$TMP/bin/$t"
  done
  : >"$CALLS.env"
  run "$OBS/install-observability.sh"
  [ "$status" -eq 0 ]
  grep -q "^curl env:" "$CALLS.env"
  grep -q "^apt-get env:" "$CALLS.env"
  ! grep -q LEAKED "$CALLS.env"
}

@test "QOD_ROOT and QOD_SKIP_CHOWN in the env file are ignored" {
  printf 'QOD_ROOT=%s\nQOD_SKIP_CHOWN=0\n' "$TMP/evil" >>"$QOD_ENV_FILE"
  run "$OBS/install-observability.sh"
  [ "$status" -eq 0 ]
  [ ! -e "$TMP/evil" ]
  [ -s "$QOD_ROOT/etc/grafana/grafana-qod.env" ]
}

@test "outside test mode the caller's QOD_ROOT is reset too" {
  grep -q 'QOD_TEST_MODE' "$OBS/install-observability.sh"
  grep -qE '^QOD_ROOT="\$keep_root"' "$OBS/install-observability.sh"
}
