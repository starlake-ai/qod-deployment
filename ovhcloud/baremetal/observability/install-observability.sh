#!/usr/bin/env bash
# Loopback-only Prometheus + Grafana for the QoD single-node dashboard.
#   sudo ./observability/install-observability.sh
# Access: ssh -L 3000:127.0.0.1:3000 <host>, then http://localhost:3000
set -euo pipefail
shopt -s lastpipe   # pipes into install_content must update CHANGED in this shell
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../lib/common.sh
. "$HERE/../lib/common.sh"
QOD_TAG="v0.9.11"
DASH_URL="https://raw.githubusercontent.com/starlake-ai/quack-on-demand/$QOD_TAG/observability/grafana-dashboard-single.json"

[ "$(id -u)" = 0 ] || die "run as root"
load_env_file "${QOD_ENV_FILE:-/etc/qod/qod.env}"
[ -n "${QOD_DEPLOY_GRAFANA_ADMIN_PASSWORD:-}" ] || die "QOD_DEPLOY_GRAFANA_ADMIN_PASSWORD is not set"

if [ ! -f "$QOD_ROOT/etc/apt/sources.list.d/grafana.list" ]; then
  install -d -m 755 "$QOD_ROOT/etc/apt/keyrings" "$QOD_ROOT/etc/apt/sources.list.d"
  curl -fsSL https://apt.grafana.com/gpg.key | gpg --dearmor --yes -o "$QOD_ROOT/etc/apt/keyrings/grafana.gpg"
  echo "deb [signed-by=/etc/apt/keyrings/grafana.gpg] https://apt.grafana.com stable main" >"$QOD_ROOT/etc/apt/sources.list.d/grafana.list"
  apt-get update -qq; CHANGED=$((CHANGED + 1))
  log "changed: grafana apt repository"
fi
ensure_pkgs prometheus grafana

# Fetch the dashboard first: a failed download must never overwrite the installed copy with an empty file.
dashboard="$(curl -fsSL "$DASH_URL")"
[ -n "$dashboard" ] || die "empty dashboard download from $DASH_URL"

before=$CHANGED
install_file "$HERE/prometheus.yml" /etc/prometheus/prometheus.yml 644 root:root
printf 'ARGS="--web.listen-address=127.0.0.1:9090"\n' | install_content /etc/default/prometheus 644 root:root
if [ "$CHANGED" -gt "$before" ]; then systemctl restart prometheus; fi

before=$CHANGED
install_file "$HERE/grafana-datasource.yaml" /etc/grafana/provisioning/datasources/qod.yaml 640 root:grafana
install_file "$HERE/grafana-dashboards.yaml" /etc/grafana/provisioning/dashboards/qod.yaml 640 root:grafana
printf '%s\n' "$dashboard" | install_content /var/lib/grafana/dashboards/grafana-dashboard-single.json 644 grafana:grafana
# printf is a builtin: the password never reaches an argv.
printf '[Service]\nEnvironment=GF_SERVER_HTTP_ADDR=127.0.0.1\nEnvironment=GF_SECURITY_ADMIN_PASSWORD=%s\nEnvironment=GF_AUTH_ANONYMOUS_ENABLED=false\n' \
  "$QOD_DEPLOY_GRAFANA_ADMIN_PASSWORD" | install_content /etc/systemd/system/grafana-server.service.d/10-qod.conf 600 root:root
if [ "$CHANGED" -gt "$before" ]; then
  systemctl daemon-reload
  systemctl enable grafana-server >/dev/null 2>&1
  systemctl restart grafana-server
fi
systemctl enable --now prometheus grafana-server >/dev/null 2>&1
echo "install-observability.sh: done, changed: $CHANGED"
