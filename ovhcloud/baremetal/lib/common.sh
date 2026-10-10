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
    DEBIAN_FRONTEND=noninteractive dpkg --configure -a
    CHANGED=$((CHANGED + 1))
    log "changed: dpkg --configure -a (interrupted installs repaired)"
  fi
  for p in "$@"; do
    [ "$(dpkg-query -W -f='${db:Status-Status}' "$p" 2>/dev/null)" = installed ] || missing+=("$p")
  done
  [ "${#missing[@]}" -eq 0 ] && return 0
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}"
  CHANGED=$((CHANGED + 1))
  log "changed: packages ${missing[*]}"
}

# ssh_peer_ips: one IP per line for every SSH peer we can see: established TCP
# sessions to local port 22 (works under sudo, which strips SSH_CLIENT), plus
# SSH_CONNECTION / SSH_CLIENT / `who -m` when present. IPv4-mapped IPv6 is
# normalised to IPv4.
ssh_peer_ips() {
  {
    ss -Htn state established '( sport = :22 )' 2>/dev/null | awk '{print $4}'
    printf '%s\n' "${SSH_CONNECTION:-}" "${SSH_CLIENT:-}"
    who -m 2>/dev/null | sed -n 's/.*(\(.*\)).*/\1/p'
  } | awk '
    NF {
      p = $1
      if (p ~ /^\[/) { sub(/\]:[0-9]+$/, "", p); sub(/^\[/, "", p) }
      else if (p ~ /^[0-9.]+:[0-9]+$/) { sub(/:[0-9]+$/, "", p) }
      sub(/%.*/, "", p)
      sub(/^::ffff:/, "", p)
      if (p ~ /^[0-9a-fA-F:.]+$/ && p ~ /[.:]/) print p
    }' | sort -u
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
