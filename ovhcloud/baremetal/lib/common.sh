#!/usr/bin/env bash
# Shared helpers for the OVHcloud bare metal scripts. Sourced, never executed.
# shellcheck disable=SC2034 # CHANGED and QOD_ROOT are read by the sourcing scripts

QOD_ROOT="${QOD_ROOT:-}"
CHANGED="${CHANGED:-0}"

log()  { printf '[qod] %s\n' "$*"; }
warn() { printf '[qod] WARN: %s\n' "$*" >&2; }
die()  { printf '[qod] ERROR: %s\n' "$*" >&2; exit 1; }

# Parse a systemd-style env file without eval: KEY=VALUE per line.
load_env_file() {
  local file="$1" line key val
  [ -r "$file" ] || die "cannot read $file"
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    key="${line%%=*}"
    val="${line#*=}"
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    if [[ "$val" == \"*\" && ${#val} -ge 2 ]]; then val="${val:1:${#val}-2}"
    elif [[ "$val" == \'*\' && ${#val} -ge 2 ]]; then val="${val:1:${#val}-2}"; fi
    export "$key=$val"
  done <"$file"
}

# unexport_env_file FILE: keep FILE's keys as shell variables but stop exporting them, so
# children (apt maintainer scripts, curl, gpg, uv) never inherit secrets.
unexport_env_file() {
  local line key
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    key="${line%%=*}"
    if [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
      # shellcheck disable=SC2163 # key holds the variable NAME to un-export
      export -n "$key"
    fi
  done <"$1"
}

# install_content DST MODE OWNER  (content on stdin)
install_content() {
  local dst="$QOD_ROOT$1" mode="$2" owner="$3" tmp
  tmp="$(mktemp)"
  cat >"$tmp"
  mkdir -p "$(dirname "$dst")"
  if [ -f "$dst" ] && cmp -s "$tmp" "$dst" && [ "$(stat -c %a "$dst")" = "$mode" ]; then
    rm -f "$tmp"; return 0
  fi
  install -m "$mode" "$tmp" "$dst"
  rm -f "$tmp"
  [ "${QOD_SKIP_CHOWN:-0}" = 1 ] || chown "$owner" "$dst"
  CHANGED=$((CHANGED + 1))
  log "changed: $1"
}

install_file() { install_content "$2" "$3" "$4" <"$1"; }

ensure_pkgs() {
  local missing=() p
  if [ -n "$(dpkg --audit 2>/dev/null)" ]; then
    flock -w 300 /var/lib/dpkg/lock-frontend true   # wait for a running apt/dpkg
    DEBIAN_FRONTEND=noninteractive dpkg --configure -a
    CHANGED=$((CHANGED + 1))
    log "changed: dpkg --configure -a (interrupted installs repaired)"
  fi
  for p in "$@"; do
    [ "$(dpkg-query -W -f='${db:Status-Status}' "$p" 2>/dev/null)" = installed ] || missing+=("$p")
  done
  [ "${#missing[@]}" -eq 0 ] && return 0
  apt-get -o DPkg::Lock::Timeout=300 update -qq
  DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y --no-install-recommends "${missing[@]}"
  CHANGED=$((CHANGED + 1))
  log "changed: packages ${missing[*]}"
}

# with_policy_rc_guard CMD...: run CMD (a package install) with a policy-rc.d that forbids
# maintainer scripts to start services, so no daemon (Caddy, Grafana...) runs with its stock
# config before ours is in place. The file is created only when absent and removed after CMD,
# or by the EXIT trap when CMD fails under set -e. Callers must not rely on their own EXIT trap
# across this call. CMD runs in this shell (CHANGED survives) and with errexit intact.
POLICY_RC_OURS=""
_policy_rc_cleanup() { if [ -n "$POLICY_RC_OURS" ]; then rm -f "$POLICY_RC_OURS"; POLICY_RC_OURS=""; fi; }
with_policy_rc_guard() {
  local policy="$QOD_ROOT/usr/sbin/policy-rc.d" ours=0
  if [ ! -e "$policy" ]; then
    mkdir -p "$(dirname "$policy")"
    printf '#!/bin/sh\nexit 101\n' >"$policy"; chmod 755 "$policy"
    POLICY_RC_OURS="$policy"; ours=1
    trap '_policy_rc_cleanup' EXIT
  fi
  "$@"
  _policy_rc_cleanup
  if [ "$ours" = 1 ]; then trap - EXIT; fi
}

# _norm_peer RAW: print the bare IP of an ss peer ("1.2.3.4:5", "[v6]:5",
# "[fe80::1]%eth0:5", "[::ffff:1.2.3.4]:5"); return 1 when it does not parse.
_norm_peer() {
  local p="$1"
  [[ "$p" =~ ^(.+):[0-9]+$ ]] || return 1
  p="${BASH_REMATCH[1]}"
  p="${p%%%*}"                 # drop a %zone suffix
  p="${p#[}"; p="${p%]}"       # drop brackets
  p="${p#::ffff:}"             # IPv4-mapped IPv6
  [[ "$p" =~ ^[0-9a-fA-F:.]+$ && "$p" == *[.:]* ]] || return 1
  printf '%s\n' "$p"
}

# ssh_peer_ips: one entry per line for each AUTHENTICATED SSH peer we can see.
# Sources: (1) the first SSH_CONNECTION found walking up from this process to
# pid 1 through ${QOD_PROC_ROOT:-/proc} (sudo's own process keeps it even though
# env_reset strips it from ours); (2) established sockets on local port 22
# whose owning sshd process is post-auth ("sshd: user@pts/N" or "@notty"; OpenSSH
# 9.8+ names it "sshd-session: user@..."), so
# pre-auth internet scanners (cmdline "[preauth]", "[net]", "[priv]") are
# ignored. A peer that cannot be parsed is warned about and printed raw, so the
# caller's CIDR check rejects it (fail closed).
ssh_peer_ips() {
  local root="${QOD_PROC_ROOT:-/proc}" pid="$$" i env line raw ip pids cmd ok pp
  if [ -n "${SSH_CONNECTION:-}" ]; then printf '%s\n' "${SSH_CONNECTION%% *}"; fi
  for i in $(seq 1 64); do
    [ -n "$pid" ] && [ "$pid" -gt 1 ] 2>/dev/null || break
    env="$({ tr '\0' '\n' <"$root/$pid/environ"; } 2>/dev/null | sed -n 's/^SSH_CONNECTION=//p' | head -1 || true)"
    if [ -n "$env" ]; then printf '%s\n' "${env%% *}"; break; fi
    pp="$(sed 's/.*) //' "$root/$pid/stat" 2>/dev/null | awk '{print $2}' || true)"
    pid="$pp"
  done
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    raw="$(awk '{print $4}' <<<"$line")"
    pids="$(grep -o 'pid=[0-9]*' <<<"$line" | cut -d= -f2 || true)"
    ok=0
    for pid in $pids; do
      cmd="$({ tr '\0' ' ' <"$root/$pid/cmdline"; } 2>/dev/null || true)"
      if [[ "$cmd" =~ sshd(-session)?:\ [^\ ]+@ ]]; then ok=1; break; fi
    done
    [ "$ok" = 1 ] || continue
    if ip="$(_norm_peer "$raw")"; then printf '%s\n' "$ip"
    else warn "cannot parse SSH peer address '$raw': treating it as not allowed"; printf '%s\n' "$raw"; fi
  done < <(ss -Htnp state established '( sport = :22 )' 2>/dev/null)
}

ip_in_cidrs() {
  python3 - "$1" "$2" <<'PY'
import ipaddress, sys
ip = ipaddress.ip_address(sys.argv[1])
sys.exit(0 if any(ip in ipaddress.ip_network(c, strict=False) for c in sys.argv[2].split()) else 1)
PY
}

# aws_as AK_VAR SK_VAR ENDPOINT aws-args...: pinned AWS CLI against OVH Object
# Storage. Takes variable NAMES so credentials travel only through the
# environment, never argv.
AWSCLI_PIN="1.36.0"
aws_as() {
  local ak="${!1}" sk="${!2}" ep="$3"; shift 3
  AWS_ACCESS_KEY_ID="$ak" AWS_SECRET_ACCESS_KEY="$sk" AWS_DEFAULT_REGION="${QOD_S3_REGION:-gra}" \
    uvx --quiet --from "awscli==$AWSCLI_PIN" aws --endpoint-url "$ep" "$@"
}
