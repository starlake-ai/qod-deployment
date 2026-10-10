#!/usr/bin/env bash
# Idempotent host bootstrap for QoD on OVHcloud bare metal (spec section 7).
# Run as root on Ubuntu 24.04 LTS from a checkout of ovhcloud/baremetal:
#   sudo ./install.sh
# First run without /etc/qod/qod.env installs the example and stops: fill it,
# then re-run. Safe to re-run any time; the last line reports what changed.
set -euo pipefail
# `render_x | install_content ...` must run install_content in THIS shell so
# its CHANGED increment survives (lastpipe works in non-interactive bash).
shopt -s lastpipe

QOD_PIN="0.9.11"     # the one place the QoD release is pinned; upgrading is a deliberate edit
UV_PIN="0.7.3"

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/common.sh
. "$HERE/lib/common.sh"
# shellcheck source=lib/env.sh
. "$HERE/lib/env.sh"
# shellcheck source=lib/render.sh
. "$HERE/lib/render.sh"

ENV_FILE="${QOD_ENV_FILE:-/etc/qod/qod.env}"
LIVE=1
{ [ "${QOD_INSTALL_SKIP_LIVE:-0}" = 1 ] || [ ! -d /run/systemd/system ]; } && LIVE=0
[ "$(id -u)" = 0 ] || die "run as root"
grep -q 'VERSION_ID="24.04"' /etc/os-release || warn "tested on Ubuntu 24.04 only"

# --- service user and directories -------------------------------------------
if ! id -u qod >/dev/null 2>&1; then
  useradd --system --home-dir /var/lib/qod --shell /usr/sbin/nologin qod
  CHANGED=$((CHANGED + 1)); log "changed: user qod"
fi
ensure_dir() { # path mode owner
  if [ ! -d "$1" ] || [ "$(stat -c '%a %U:%G' "$1")" != "$2 $3" ]; then
    mkdir -p "$1"; chmod "$2" "$1"; chown "$3" "$1"
    CHANGED=$((CHANGED + 1)); log "changed: dir $1"
  fi
}
ensure_dir /etc/qod 750 root:qod
ensure_dir /etc/qod/tls 700 qod:qod
ensure_dir /var/lib/qod 750 qod:qod
ensure_dir /var/lib/qod/cache 750 qod:qod
ensure_dir /fastdisk 755 root:root
ensure_dir /fastdisk/duckdb-tmp 700 qod:qod

# --- env file: install the example on first run, then require it filled -----
if [ ! -f "$ENV_FILE" ]; then
  install -m 600 -o qod -g qod "$HERE/qod.env.example" "$ENV_FILE"
  die "installed $ENV_FILE from the example: fill every change-me, then re-run install.sh"
fi
if [ "$(stat -c '%a %U' "$ENV_FILE")" != "600 qod" ]; then
  chmod 600 "$ENV_FILE"; chown qod:qod "$ENV_FILE"
  CHANGED=$((CHANGED + 1)); log "changed: $ENV_FILE ownership"
fi
load_env_file "$ENV_FILE"
validate_env || die "fix $ENV_FILE (errors above), then re-run"

# --- packages ----------------------------------------------------------------
if [ "$CHANGED" -gt 0 ] || ! dpkg -s caddy >/dev/null 2>&1; then apt-get update -qq; fi
ensure_pkgs ca-certificates curl jq python3 openssl nftables postgresql-client \
  openjdk-21-jre-headless caddy

# --- uv and the pinned qod CLI (system-wide, not in a user home) -------------
if ! /usr/local/bin/uv --version 2>/dev/null | grep -q "^uv $UV_PIN"; then
  curl -LsSf "https://astral.sh/uv/$UV_PIN/install.sh" | env UV_INSTALL_DIR=/usr/local/bin UV_NO_MODIFY_PATH=1 sh
  CHANGED=$((CHANGED + 1)); log "changed: uv $UV_PIN"
fi
export UV_TOOL_DIR=/opt/qod/tools UV_TOOL_BIN_DIR=/usr/local/bin
if ! /usr/local/bin/uv tool list 2>/dev/null | grep -q "^qod v$QOD_PIN$"; then
  /usr/local/bin/uv tool install --force "qod==$QOD_PIN"
  CHANGED=$((CHANGED + 1)); log "changed: qod $QOD_PIN"
fi

# --- deploy scripts copy (units and timers call into it) ---------------------
for f in lib/common.sh lib/env.sh lib/render.sh lib/sizing.sh; do
  install_file "$HERE/$f" "/opt/qod-deploy/$f" 644 root:root
done
for f in preflight.sh caddy-cert-hook.sh provision-demo.sh; do
  if [ -f "$HERE/$f" ]; then install_file "$HERE/$f" "/opt/qod-deploy/$f" 755 root:root; fi
done
if [ -d "$HERE/provision" ]; then
  for f in "$HERE"/provision/*; do install_file "$f" "/opt/qod-deploy/provision/$(basename "$f")" 644 root:root; done
fi

# --- firewall ------------------------------------------------------------------
# Both the rendered sets and the ruleset count: a change to either reloads nft.
before=$CHANGED
render_firewall_sets | install_content /etc/qod/firewall-sets.nft 644 root:root
install_file "$HERE/firewall.nft" /etc/nftables.conf 755 root:root
fw_changed=$(( CHANGED - before ))
if [ "$LIVE" = 1 ]; then
  if [ -n "${SSH_CLIENT:-}" ]; then
    ssh_ip="${SSH_CLIENT%% *}"
    ip_in_cidrs "$ssh_ip" "$QOD_DEPLOY_ADMIN_CIDRS" \
      || die "your SSH source $ssh_ip is not in QOD_DEPLOY_ADMIN_CIDRS: refusing to apply a firewall that locks you out"
  fi
  systemctl is-enabled --quiet nftables || { systemctl enable nftables; CHANGED=$((CHANGED + 1)); }
  if [ "$fw_changed" -gt 0 ] || ! nft list table inet qod >/dev/null 2>&1; then nft -f /etc/nftables.conf; fi
fi

# --- vRack private interface ------------------------------------------------
before=$CHANGED
render_vrack_netplan | install_content /etc/netplan/60-qod-vrack.yaml 600 root:root
if [ "$LIVE" = 1 ] && [ "$CHANGED" -gt "$before" ]; then netplan apply; fi

# --- Caddy -------------------------------------------------------------------
before=$CHANGED
install_file "$HERE/Caddyfile" /etc/caddy/Caddyfile 644 root:root
render_caddy_env | install_content /etc/qod/caddy.env 644 root:root
printf '[Service]\nEnvironmentFile=/etc/qod/caddy.env\n' \
  | install_content /etc/systemd/system/caddy.service.d/10-qod.conf 644 root:root
caddy_changed=$(( CHANGED - before ))

# --- systemd units -------------------------------------------------------------
before=$CHANGED
for u in qod-manager.service qod-cert-sync.service qod-cert-sync.timer; do
  install_file "$HERE/systemd/$u" "/etc/systemd/system/$u" 644 root:root
done
# The path unit watches the domain's certificate file, so it is rendered from QOD_DEPLOY_DOMAIN.
render_cert_sync_path | install_content /etc/systemd/system/qod-cert-sync.path 644 root:root
render_version_dropin "$QOD_PIN" \
  | install_content /etc/systemd/system/qod-manager.service.d/10-version.conf 644 root:root
units_changed=$(( CHANGED - before + caddy_changed ))

# Enable a unit. With a running systemd use systemctl; without one (container),
# create the WantedBy symlinks from the unit's [Install] section ourselves.
enable_unit() {
  local u="$1" f="" d t made=0
  if [ "$LIVE" = 1 ]; then
    if ! systemctl is-enabled --quiet "$u" 2>/dev/null; then
      systemctl enable "$u" >/dev/null
      CHANGED=$((CHANGED + 1)); log "changed: enabled $u"
    fi
    return 0
  fi
  for d in /etc/systemd/system /usr/lib/systemd/system /lib/systemd/system; do
    [ -f "$d/$u" ] && { f="$d/$u"; break; }
  done
  [ -n "$f" ] || die "unit file for $u not found"
  for t in $(sed -n 's/^WantedBy=//p' "$f"); do
    if [ ! -L "/etc/systemd/system/$t.wants/$u" ]; then
      mkdir -p "/etc/systemd/system/$t.wants"
      ln -s "$f" "/etc/systemd/system/$t.wants/$u"
      made=1
    fi
  done
  if [ "$made" = 1 ]; then CHANGED=$((CHANGED + 1)); log "changed: enabled $u"; fi
}
for u in caddy.service qod-cert-sync.path qod-cert-sync.timer qod-manager.service; do
  enable_unit "$u"
done

if [ "$LIVE" = 1 ]; then
  if [ "$units_changed" -gt 0 ]; then systemctl daemon-reload; fi
  if [ "$caddy_changed" -gt 0 ]; then systemctl restart caddy; else systemctl start caddy; fi
  systemctl start qod-cert-sync.path qod-cert-sync.timer
  systemctl start qod-cert-sync.service || true
fi

log "next: sudo /opt/qod-deploy/preflight.sh && sudo systemctl start qod-manager && sudo /opt/qod-deploy/provision-demo.sh"
echo "install.sh: done, changed: $CHANGED"
