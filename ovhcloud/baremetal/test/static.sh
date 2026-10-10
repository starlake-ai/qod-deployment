#!/usr/bin/env bash
# Static validation in throwaway containers: nft syntax, Caddyfile, systemd units.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

echo "== nft -c firewall.nft"
( . "$ROOT/lib/common.sh"; . "$ROOT/lib/render.sh"
  load_env_file "$ROOT/test/fixtures/qod.env.valid"; render_firewall_sets ) >"$TMP/firewall-sets.nft"
docker run --rm --cap-add NET_ADMIN -v "$ROOT:/code:ro" -v "$TMP:/etc/qod:ro" ubuntu:24.04 bash -c \
  'apt-get update -qq >/dev/null && apt-get install -y -qq nftables >/dev/null && nft -c -f /code/firewall.nft && echo OK'
