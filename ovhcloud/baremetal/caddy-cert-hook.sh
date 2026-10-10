#!/usr/bin/env bash
# Copy Caddy's certificate for $QOD_DEPLOY_DOMAIN to /etc/qod/tls as
# fullchain.pem + PKCS8 privkey.pem (the Quack front door rejects PKCS1), then
# restart qod-manager only if something changed. Run by qod-cert-sync.path
# (on renewal) and qod-cert-sync.timer (hourly safety net). Idempotent.
# A manager that refused to boot (preflight --boot exit 78: no certificate yet, or
# expired) is failed, and try-restart ignores failed units: it is reset and started.
set -euo pipefail

if [ -z "${QOD_DEPLOY_DOMAIN:-}" ] && [ -r /etc/qod/caddy.env ]; then
  # shellcheck disable=SC1091
  . /etc/qod/caddy.env
fi
: "${QOD_DEPLOY_DOMAIN:?QOD_DEPLOY_DOMAIN not set}"
SRC="${CADDY_CERT_DIR:-/var/lib/caddy/.local/share/caddy/certificates/acme-v02.api.letsencrypt.org-directory/$QOD_DEPLOY_DOMAIN}"
DEST="${QOD_TLS_DIR:-/etc/qod/tls}"
OWNER="${QOD_TLS_OWNER:-qod:qod}"
CRT="$SRC/$QOD_DEPLOY_DOMAIN.crt"
KEY="$SRC/$QOD_DEPLOY_DOMAIN.key"

if [ ! -s "$CRT" ] || [ ! -s "$KEY" ]; then
  echo "caddy-cert-hook: no certificate yet in $SRC"
  exit 0
fi

umask 077
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"; rm -f "$DEST/.fullchain.pem.new" "$DEST/.privkey.pem.new"' EXIT
cp "$CRT" "$WORK/fullchain.pem"
openssl pkey -in "$KEY" -out "$WORK/privkey.pem"

# Caddy writes .crt and .key separately: refuse a half-renewed pair.
openssl x509 -in "$WORK/fullchain.pem" -noout -pubkey >"$WORK/cert.pub"
openssl pkey -in "$WORK/privkey.pem" -pubout >"$WORK/key.pub"
if ! cmp -s "$WORK/cert.pub" "$WORK/key.pub"; then
  echo "caddy-cert-hook: certificate and key do not match yet (renewal in progress?), retrying on the next trigger"
  exit 0
fi

STAMP="$DEST/.synced"
SUM="$(cat "$WORK/fullchain.pem" "$WORK/privkey.pem" | sha256sum | cut -d' ' -f1)"
if cmp -s "$WORK/fullchain.pem" "$DEST/fullchain.pem" 2>/dev/null \
   && cmp -s "$WORK/privkey.pem" "$DEST/privkey.pem" 2>/dev/null \
   && [ "$(cat "$STAMP" 2>/dev/null || true)" = "$SUM" ]; then
  echo "caddy-cert-hook: unchanged"
  exit 0
fi

mkdir -p "$DEST"
chown "$OWNER" "$DEST"
chmod 700 "$DEST"
# Temp names inside $DEST (same filesystem) then rename: readers never see a missing file.
# Certificate first, key last.
install -o "${OWNER%%:*}" -g "${OWNER##*:}" -m 600 "$WORK/fullchain.pem" "$DEST/.fullchain.pem.new"
install -o "${OWNER%%:*}" -g "${OWNER##*:}" -m 600 "$WORK/privkey.pem" "$DEST/.privkey.pem.new"
mv -f "$DEST/.fullchain.pem.new" "$DEST/fullchain.pem"
mv -f "$DEST/.privkey.pem.new" "$DEST/privkey.pem"
if systemctl is-enabled --quiet qod-manager.service && systemctl is-failed --quiet qod-manager.service; then
  echo "caddy-cert-hook: certificate updated, qod-manager is failed: resetting and starting it"
  systemctl reset-failed qod-manager.service
  systemctl start qod-manager.service
else
  echo "caddy-cert-hook: certificate updated, restarting qod-manager"
  systemctl try-restart qod-manager.service
fi
# Stamp only after a successful (re)start, so a failure is retried next run.
printf '%s\n' "$SUM" >"$STAMP"
