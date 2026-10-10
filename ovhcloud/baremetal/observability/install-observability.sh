#!/usr/bin/env bash
# Loopback-only Prometheus + Grafana for the QoD single-node dashboard.
#   sudo ./observability/install-observability.sh
# GF_SECURITY_ADMIN_PASSWORD only applies on Grafana's first start; to rotate it later
# use the grafana-cli command documented in backup.md.
# Access: ssh -L 3000:127.0.0.1:3000 <host>, then http://localhost:3000
set -euo pipefail
shopt -s lastpipe   # pipes into install_content must update CHANGED in this shell
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../lib/common.sh
. "$HERE/../lib/common.sh"
# Dashboard release; stamped next to the dashboard so a bump re-downloads it (README, Upgrading QoD).
QOD_TAG="v0.9.11"
DASH_URL="https://raw.githubusercontent.com/starlake-ai/quack-on-demand/$QOD_TAG/observability/grafana-dashboard-single.json"

[ "$(id -u)" = 0 ] || die "run as root"
# Debug knobs of lib/common.sh never come from the env file or the caller, as in install.sh;
# only the bats suite (QOD_TEST_MODE=1, read before the env file is loaded) keeps its temp root.
keep_root=""; keep_skip=""
if [ "${QOD_TEST_MODE:-0}" = 1 ]; then keep_root="$QOD_ROOT"; keep_skip="${QOD_SKIP_CHOWN:-}"; fi
ENV_FILE="${QOD_ENV_FILE:-/etc/qod/qod.env}"
load_env_file "$ENV_FILE"
QOD_ROOT="$keep_root"; unset QOD_SKIP_CHOWN
if [ -n "$keep_skip" ]; then QOD_SKIP_CHOWN="$keep_skip"; fi
# Secrets stay shell variables (the Grafana password is written with the printf builtin);
# apt, curl and gpg must not inherit them.
unexport_env_file "$ENV_FILE"
[ -n "${QOD_DEPLOY_GRAFANA_ADMIN_PASSWORD:-}" ] || die "QOD_DEPLOY_GRAFANA_ADMIN_PASSWORD is not set"

if [ ! -f "$QOD_ROOT/etc/apt/sources.list.d/grafana.list" ]; then
  install -d -m 755 "$QOD_ROOT/etc/apt/keyrings" "$QOD_ROOT/etc/apt/sources.list.d"
  curl -fsSL https://apt.grafana.com/gpg.key | gpg --dearmor --yes -o "$QOD_ROOT/etc/apt/keyrings/grafana.gpg"
  echo "deb [signed-by=/etc/apt/keyrings/grafana.gpg] https://apt.grafana.com stable main" >"$QOD_ROOT/etc/apt/sources.list.d/grafana.list"
  apt-get update -qq; CHANGED=$((CHANGED + 1))
  log "changed: grafana apt repository"
fi
# Block the package postinst auto-start (both daemons would otherwise listen on all
# interfaces until we configure them); they are started after configuration below.
with_policy_rc_guard ensure_pkgs prometheus grafana

dashfile="$QOD_ROOT/var/lib/grafana/dashboards/grafana-dashboard-single.json"
tagfile="$QOD_ROOT/var/lib/grafana/dashboards/.qod-dashboard-tag"
# Fetch the dashboard first: a failed download must never overwrite the installed copy with an
# empty file, and an existing non-empty copy of the same tag is kept so a GitHub outage cannot
# fail a re-run. A QOD_TAG bump (stamp differs) downloads it again.
dashboard=""
if [ ! -s "$dashfile" ] || [ "$(cat "$tagfile" 2>/dev/null || true)" != "$QOD_TAG" ]; then
  dashboard="$(curl -fsSL "$DASH_URL")"
  [ -n "$dashboard" ] || die "empty dashboard download from $DASH_URL"
fi

before=$CHANGED
install_file "$HERE/prometheus.yml" /etc/prometheus/prometheus.yml 644 root:root
printf 'ARGS="--web.listen-address=127.0.0.1:9090"\n' | install_content /etc/default/prometheus 644 root:root
if [ "$CHANGED" -gt "$before" ]; then systemctl restart prometheus; fi

before=$CHANGED
install_file "$HERE/grafana-datasource.yaml" /etc/grafana/provisioning/datasources/qod.yaml 640 root:grafana
install_file "$HERE/grafana-dashboards.yaml" /etc/grafana/provisioning/dashboards/qod.yaml 640 root:grafana
if [ -n "$dashboard" ]; then
  printf '%s\n' "$dashboard" | install_content /var/lib/grafana/dashboards/grafana-dashboard-single.json 644 grafana:grafana
  printf '%s\n' "$QOD_TAG" | install_content /var/lib/grafana/dashboards/.qod-dashboard-tag 644 grafana:grafana
fi
# The secret lives in a 600 env file (printf is a builtin: never on an argv). It must not sit in the
# unit drop-in: unit Environment= properties are world-readable via systemctl show.
printf 'GF_SECURITY_ADMIN_PASSWORD=%s\n' "$QOD_DEPLOY_GRAFANA_ADMIN_PASSWORD" \
  | install_content /etc/grafana/grafana-qod.env 600 root:root
printf '[Service]\nEnvironmentFile=/etc/grafana/grafana-qod.env\nEnvironment=GF_SERVER_HTTP_ADDR=127.0.0.1\nEnvironment=GF_AUTH_ANONYMOUS_ENABLED=false\n' \
  | install_content /etc/systemd/system/grafana-server.service.d/10-qod.conf 644 root:root
if [ "$CHANGED" -gt "$before" ]; then
  systemctl daemon-reload
  systemctl enable grafana-server >/dev/null 2>&1
  systemctl restart grafana-server
fi
systemctl enable --now prometheus grafana-server >/dev/null 2>&1
echo "install-observability.sh: done, changed: $CHANGED"
