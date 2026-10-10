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
# Debug knobs of lib/common.sh must never come from the caller or the env file.
QOD_ROOT=""; unset QOD_SKIP_CHOWN
LIVE=1
{ [ "${QOD_INSTALL_SKIP_LIVE:-0}" = 1 ] || [ ! -d /run/systemd/system ]; } && LIVE=0
[ "$(id -u)" = 0 ] || die "run as root"
grep -q 'VERSION_ID="24.04"' /etc/os-release || warn "tested on Ubuntu 24.04 only"
PENDING=/var/lib/qod-deploy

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
ensure_dir /var/lib/qod-deploy 700 root:root
ensure_dir /fastdisk 755 root:root
ensure_dir /fastdisk/duckdb-tmp 700 qod:qod

# Pending markers (always written, consumed only when LIVE): set when a config file changed, cleared only after
# the matching apply succeeded, so a failed run is retried by the next one.
mark()    { touch "$PENDING/.install-pending-$1"; }
pending() { [ -e "$PENDING/.install-pending-$1" ]; }
clear_mark() { rm -f "$PENDING/.install-pending-$1"; }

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
    if [ -f "$d/$u" ]; then f="$d/$u"; break; fi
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

# Refuse to write a firewall that would cut off any current SSH session (sudo
# strips SSH_CLIENT, so look at the real TCP sessions as well).
ssh_lockout_guard() {
  local ip peers
  peers="$(ssh_peer_ips | sort -u)"
  if [ -z "$peers" ]; then
    warn "no SSH session detected (console?): cannot check the admin CIDRs against your address"
    return 0
  fi
  while IFS= read -r ip; do
    ip_in_cidrs "$ip" "$QOD_DEPLOY_ADMIN_CIDRS" 2>/dev/null \
      || die "authenticated SSH session from $ip is not in QOD_DEPLOY_ADMIN_CIDRS: refusing to apply a firewall that locks you out"
  done <<<"$peers"
}

# Refuse a vRack interface that does not exist or carries the default route
# (that would be the public NIC: netplan would break connectivity).
vrack_nic_guard() {
  local nic="$QOD_DEPLOY_VRACK_IFACE"
  ip link show "$nic" >/dev/null 2>&1 \
    || die "QOD_DEPLOY_VRACK_IFACE=$nic does not exist on this host (see 'ip link')"
  { ip -o route show default; ip -6 -o route show default || true; } 2>/dev/null | grep -Eq "(^|[[:space:]])dev $nic([[:space:]]|$)" \
    && die "QOD_DEPLOY_VRACK_IFACE=$nic carries the default route: the vRack NIC must not be the public NIC"
  return 0
}

# --- env file: install the example on first run, then require it filled -----
if [ ! -f "$ENV_FILE" ]; then
  install -m 600 -o qod -g qod "$HERE/qod.env.example" "$ENV_FILE"
  die "installed $ENV_FILE from the example: fill every change-me, then re-run install.sh"
fi
if [ "$(stat -c '%a %U:%G' "$ENV_FILE")" != "600 qod:qod" ]; then
  chmod 600 "$ENV_FILE"; chown qod:qod "$ENV_FILE"
  CHANGED=$((CHANGED + 1)); log "changed: $ENV_FILE ownership"
fi
# validate_env needs python3 (CIDR checks): install prerequisites before it runs.
ensure_pkgs ca-certificates curl python3
load_env_file "$ENV_FILE"
validate_env || die "fix $ENV_FILE (errors above), then re-run"
# Secrets stay shell variables for the renderers; children (curl|sh, uv, apt
# maintainer scripts) must not inherit them.
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in ''|'#'*) continue ;; esac
  key="${line%%=*}"
  if [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
    # shellcheck disable=SC2163 # key holds the variable NAME to un-export
    export -n "$key"
  fi
done <"$ENV_FILE"
QOD_ROOT=""; unset QOD_SKIP_CHOWN

# --- packages ----------------------------------------------------------------
ensure_pkgs ca-certificates curl jq python3 openssl nftables postgresql-client \
  openjdk-21-jre-headless caddy

# --- uv and the pinned qod CLI (system-wide, not in a user home) -------------
qod_changed=0
if ! /usr/local/bin/uv --version 2>/dev/null | grep -Eq "^uv ${UV_PIN}( |$)"; then
  curl -LsSf "https://astral.sh/uv/$UV_PIN/install.sh" | env UV_INSTALL_DIR=/usr/local/bin UV_NO_MODIFY_PATH=1 sh
  CHANGED=$((CHANGED + 1)); log "changed: uv $UV_PIN"
fi
export UV_TOOL_DIR=/opt/qod/tools UV_TOOL_BIN_DIR=/usr/local/bin
if ! /usr/local/bin/uv tool list 2>/dev/null | grep -q "^qod v$QOD_PIN$"; then
  /usr/local/bin/uv tool install --force "qod==$QOD_PIN"
  CHANGED=$((CHANGED + 1)); qod_changed=1; log "changed: qod $QOD_PIN"
fi

# --- deploy scripts copy (units and timers call into it) ---------------------
for f in lib/common.sh lib/env.sh lib/render.sh lib/sizing.sh; do
  install_file "$HERE/$f" "/opt/qod-deploy/$f" 644 root:root
done
[ -f "$HERE/caddy-cert-hook.sh" ] || die "caddy-cert-hook.sh missing from $HERE"
install_file "$HERE/caddy-cert-hook.sh" /opt/qod-deploy/caddy-cert-hook.sh 755 root:root
for f in preflight.sh provision-demo.sh; do
  if [ -f "$HERE/$f" ]; then install_file "$HERE/$f" "/opt/qod-deploy/$f" 755 root:root; fi
done
if [ -d "$HERE/provision" ]; then
  shopt -s nullglob
  for f in "$HERE"/provision/*; do install_file "$f" "/opt/qod-deploy/provision/$(basename "$f")" 644 root:root; done
  shopt -u nullglob
fi

# --- firewall ------------------------------------------------------------------
# Guard first: nothing firewall-related is written if it could lock you out.
if [ "$LIVE" = 1 ]; then ssh_lockout_guard; fi
before=$CHANGED
render_firewall_sets | install_content /etc/qod/firewall-sets.nft 644 root:root
install_file "$HERE/firewall.nft" /etc/nftables.conf 755 root:root
if [ "$CHANGED" -gt "$before" ]; then mark fw; fi
if [ "$LIVE" = 1 ]; then
  if pending fw || ! nft list table inet qod >/dev/null 2>&1; then
    nft -c -f /etc/nftables.conf || die "nft -c rejected /etc/nftables.conf: not applying (rerun after fixing)"
    nft -f /etc/nftables.conf
    clear_mark fw
  fi
  enable_unit nftables.service
fi

# --- vRack private interface ------------------------------------------------
if [ "$LIVE" = 1 ]; then vrack_nic_guard; fi
before=$CHANGED
render_vrack_netplan | install_content /etc/netplan/60-qod-vrack.yaml 600 root:root
if [ "$CHANGED" -gt "$before" ]; then mark netplan; fi
if [ "$LIVE" = 1 ] && pending netplan; then netplan apply; clear_mark netplan; fi

# --- Caddy -------------------------------------------------------------------
before=$CHANGED
install_file "$HERE/Caddyfile" /etc/caddy/Caddyfile 644 root:root
render_caddy_env | install_content /etc/qod/caddy.env 644 root:root
printf '[Service]\nEnvironmentFile=/etc/qod/caddy.env\n' \
  | install_content /etc/systemd/system/caddy.service.d/10-qod.conf 644 root:root
if [ "$CHANGED" -gt "$before" ]; then mark caddy; mark units; fi

# --- systemd units -------------------------------------------------------------
before=$CHANGED
for u in qod-manager.service qod-cert-sync.service qod-cert-sync.timer; do
  b2=$CHANGED
  install_file "$HERE/systemd/$u" "/etc/systemd/system/$u" 644 root:root
  if [ "$u" = qod-manager.service ] && [ "$CHANGED" -gt "$b2" ]; then qod_changed=1; fi
done
# The path unit watches the domain's certificate file, so it is rendered from QOD_DEPLOY_DOMAIN.
b2=$CHANGED
render_cert_sync_path | install_content /etc/systemd/system/qod-cert-sync.path 644 root:root
if [ "$CHANGED" -gt "$b2" ]; then mark certpath; fi
b2=$CHANGED
render_version_dropin "$QOD_PIN" \
  | install_content /etc/systemd/system/qod-manager.service.d/10-version.conf 644 root:root
if [ "$CHANGED" -gt "$b2" ]; then qod_changed=1; fi
if [ "$CHANGED" -gt "$before" ]; then mark units; fi

for u in caddy.service qod-cert-sync.path qod-cert-sync.timer qod-manager.service; do
  enable_unit "$u"
done

if [ "$LIVE" = 1 ]; then
  if pending units; then systemctl daemon-reload; clear_mark units; fi
  if pending caddy; then systemctl reload-or-restart caddy; clear_mark caddy; else systemctl start caddy; fi
  if pending certpath; then systemctl restart qod-cert-sync.path; clear_mark certpath; fi
  systemctl start qod-cert-sync.path qod-cert-sync.timer
  systemctl start qod-cert-sync.service
  if [ "$qod_changed" = 1 ] && systemctl is-active --quiet qod-manager; then
    log "restart qod-manager to run the new version: sudo systemctl restart qod-manager"
  fi
fi

log "next: sudo /opt/qod-deploy/preflight.sh && sudo systemctl start qod-manager && sudo /opt/qod-deploy/provision-demo.sh"
echo "install.sh: done, changed: $CHANGED"
