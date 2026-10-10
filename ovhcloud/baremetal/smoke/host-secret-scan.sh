#!/usr/bin/env bash
# Runs ON the host as root (piped over ssh: `sudo bash -s < host-secret-scan.sh`).
# Prints CLEAN, or one "LEAK <where>" line per place a secret value appears, or
# "ERROR <what>" when a place could not be scanned (never a silent pass). May print
# "INFO ..." lines first. It never prints a secret value.
# Every command gets </dev/null: under `bash -s` a command that reads stdin would eat
# the rest of this script.
set -euo pipefail
ENV_FILE="${QOD_ENV_FILE:-/etc/qod/qod.env}"
QOD_BIN="${QOD_BIN:-/usr/local/bin/qod}"
MIN_LEN=8
work="$(mktemp -d)"; chmod 700 "$work"
trap 'rm -rf "$work"' EXIT
pat="$work/patterns"; : >"$pat"; chmod 600 "$pat"

[ -r "$ENV_FILE" ] || { echo "ERROR cannot read $ENV_FILE"; exit 2; }
short=0
while IFS= read -r line || [ -n "$line" ]; do
  [[ "$line" =~ ^[A-Z0-9_]*(PASSWORD|SECRET|API_KEY)[A-Z0-9_]*= ]] || continue
  val="${line#*=}"
  if [[ "$val" == \"*\" && ${#val} -ge 2 ]]; then val="${val:1:${#val}-2}"
  elif [[ "$val" == \'*\' && ${#val} -ge 2 ]]; then val="${val:1:${#val}-2}"; fi
  [ -n "$val" ] || continue
  if [ "${#val}" -lt "$MIN_LEN" ]; then short=$((short + 1)); continue; fi
  printf '%s\n' "$val" >>"$pat"
done <"$ENV_FILE"
[ "$short" = 0 ] || echo "INFO $short secret value(s) shorter than $MIN_LEN characters were not scanned"
[ -s "$pat" ] || { echo "ERROR no secret values found in $ENV_FILE, nothing to scan for"; exit 2; }

# has_secret FILE: true when any pattern occurs in FILE. No -q: grep reads all of FILE,
# so a producer is never cut off (SIGPIPE under pipefail would turn a hit into a miss).
# grep exits 0 on a hit, 1 on none, above 1 on error (an error is reported, never a pass).
has_secret() {
  local rc=0
  grep -F -f "$pat" "$1" >/dev/null 2>&1 || rc=$?
  [ "$rc" -le 1 ] || err "grep failed scanning $(basename "$1")"
  [ "$rc" = 0 ]
}

bad=0
leak() { echo "LEAK $1"; bad=1; }
err() { echo "ERROR $1"; bad=1; }

ps -eww -o args >"$work/ps" 2>/dev/null || err "ps failed"
[ -s "$work/ps" ] || err "ps produced no output"
if has_secret "$work/ps"; then leak ps; fi

journalctl -a --no-pager -q </dev/null >"$work/journal" 2>/dev/null || err "journalctl failed"
if has_secret "$work/journal"; then leak journald; fi

# initSql of every database and pool, as the manager reports it.
QOD_API_KEY="$( (grep '^QOD_API_KEY=' "$ENV_FILE" || true) | head -1 | cut -d= -f2-)"
QOD_API_KEY="${QOD_API_KEY#[\"\']}"; QOD_API_KEY="${QOD_API_KEY%[\"\']}"
[ -n "$QOD_API_KEY" ] || { echo "ERROR QOD_API_KEY missing from $ENV_FILE"; exit 2; }
export QOD_API_KEY
export QOD_MANAGER_URL="${QOD_MANAGER_URL:-http://127.0.0.1:20900}"
if "$QOD_BIN" --json tenant list </dev/null >"$work/tenants" 2>/dev/null; then
  jq -r '.. | objects | .name? | strings' "$work/tenants" >"$work/tenant-names" 2>/dev/null \
    || err "tenant list is not JSON"
  [ -s "$work/tenant-names" ] || err "no tenants listed, initSql not scanned"
  : >"$work/init"
  while IFS= read -r t; do
    if "$QOD_BIN" --json database list --tenant "$t" </dev/null >"$work/db" 2>/dev/null; then
      jq -r '.. | objects | .initSql? | strings' "$work/db" >>"$work/init" 2>/dev/null || err "database list for $t is not JSON"
    else
      err "database list for tenant $t failed"
    fi
  done <"$work/tenant-names"
else
  err "tenant list failed"
fi
if "$QOD_BIN" --json pool list </dev/null >"$work/pools" 2>/dev/null; then
  jq -r '.. | objects | .initSql? | strings' "$work/pools" >>"$work/init" 2>/dev/null || err "pool list is not JSON"
else
  err "pool list failed"
fi
if [ -f "$work/init" ] && has_secret "$work/init"; then leak initSql; fi

[ "$bad" = 0 ] && echo CLEAN
exit "$bad"
