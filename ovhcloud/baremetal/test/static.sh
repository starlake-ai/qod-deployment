#!/usr/bin/env bash
# Static validation in throwaway containers: nft syntax, Caddyfile, systemd units.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

nft_check() { # LABEL ADMIN_CIDRS CLIENT_CIDRS (empty args keep the fixture values)
  echo "== nft -c firewall.nft ($1)"
  ( . "$ROOT/lib/common.sh"; . "$ROOT/lib/render.sh"
    load_env_file "$ROOT/test/fixtures/qod.env.valid"
    # shellcheck disable=SC2034 # read by render_firewall_sets
    [ -z "$2" ] || QOD_DEPLOY_ADMIN_CIDRS="$2"
    # shellcheck disable=SC2034 # read by render_firewall_sets
    [ -z "$3" ] || QOD_DEPLOY_CLIENT_CIDRS="$3"
    render_firewall_sets ) >"$TMP/firewall-sets.nft"
  docker run --rm --cap-add NET_ADMIN -v "$ROOT:/code:ro" -v "$TMP:/etc/qod:ro" ubuntu:24.04 bash -c \
    'apt-get update -qq >/dev/null && apt-get install -y -qq nftables >/dev/null && nft -c -f /code/firewall.nft && echo OK'
}
nft_check fixture "" ""
nft_check mixed-v4-v6 "203.0.113.4/32 2001:db8::/48" "0.0.0.0/0 ::/0 198.51.100.0/24"

echo "== caddy validate"
docker run --rm -e QOD_DEPLOY_DOMAIN=qod.example.com -e QOD_DEPLOY_ACME_EMAIL=ops@example.com \
  -v "$ROOT/Caddyfile:/etc/caddy/Caddyfile:ro" caddy:2.6.2 \
  caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile

echo "== systemd-analyze verify"
( . "$ROOT/lib/common.sh"; . "$ROOT/lib/render.sh"
  load_env_file "$ROOT/test/fixtures/qod.env.valid"; render_cert_sync_path ) >"$TMP/qod-cert-sync.path"
docker run --rm -v "$ROOT/systemd:/units:ro" -v "$TMP/qod-cert-sync.path:/rendered/qod-cert-sync.path:ro" ubuntu:24.04 bash -c '
  apt-get update -qq >/dev/null && apt-get install -y -qq systemd >/dev/null
  useradd --system qod
  mkdir -p /opt/qod-deploy /var/lib/qod /fastdisk/duckdb-tmp /etc/qod \
    /var/lib/caddy/.local/share/caddy/certificates/acme-v02.api.letsencrypt.org-directory
  for f in /opt/qod-deploy/preflight.sh /opt/qod-deploy/caddy-cert-hook.sh /usr/local/bin/qod; do
    printf "#!/bin/sh\n" >"$f"; chmod +x "$f"; done
  touch /etc/qod/qod.env /etc/qod/caddy.env
  cp /units/* /rendered/* /etc/systemd/system/
  systemd-analyze verify /etc/systemd/system/qod-manager.service \
    /etc/systemd/system/qod-cert-sync.service /etc/systemd/system/qod-cert-sync.path \
    /etc/systemd/system/qod-cert-sync.timer >/tmp/v 2>&1; rc=$?
  cat /tmp/v
  [ "$rc" -eq 0 ] && ! grep -qiE "error|unknown|invalid" /tmp/v && echo OK'

echo "== promtool check config"
docker run --rm --entrypoint promtool -v "$ROOT/observability/prometheus.yml:/p/prometheus.yml:ro" \
  prom/prometheus:v2.45.0 check config /p/prometheus.yml

echo "== grafana provisioning yaml parses"
docker run --rm -v "$ROOT/observability:/o:ro" python:3-alpine sh -c \
  'pip install -q pyyaml >/dev/null 2>&1 && python -c "
import yaml
for f in (\"grafana-datasource.yaml\", \"grafana-dashboards.yaml\"):
    d = yaml.safe_load(open(\"/o/\" + f)); assert d[\"apiVersion\"] == 1, f
print(\"OK\")"'
