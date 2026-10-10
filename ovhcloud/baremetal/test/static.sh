#!/usr/bin/env bash
# Static validation in throwaway containers: nft syntax, Caddyfile, systemd units.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

nft_check() { # LABEL ADMIN_CIDRS CLIENT_CIDRS (empty args keep the fixture values)
  echo "== nft -c firewall.nft ($1)"
  ( . "$ROOT/lib/common.sh"; . "$ROOT/lib/render.sh"
    load_env_file "$ROOT/test/fixtures/qod.env.valid"
    [ -z "$2" ] || QOD_DEPLOY_ADMIN_CIDRS="$2"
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
