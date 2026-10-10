load helpers
setup() {
  setup_common
  export QOD_DEPLOY_DOMAIN=qod.example.com
  export CADDY_CERT_DIR="$TMP/caddy/$QOD_DEPLOY_DOMAIN" QOD_TLS_DIR="$TMP/tls" QOD_TLS_OWNER=root:root
  mkdir -p "$CADDY_CERT_DIR"
  sysctl_by_verb   # default: enabled and running
}
teardown() { teardown_common; }

mkcert() { # RSA PKCS1 key like Caddy's rsa2048 key_type writes
  openssl req -x509 -newkey rsa:2048 -nodes -subj "/CN=$QOD_DEPLOY_DOMAIN" -days 2 \
    -keyout "$TMP/k.pem" -out "$CADDY_CERT_DIR/$QOD_DEPLOY_DOMAIN.crt" 2>/dev/null
  openssl rsa -in "$TMP/k.pem" -traditional -out "$CADDY_CERT_DIR/$QOD_DEPLOY_DOMAIN.key" 2>/dev/null
}

@test "no cert yet exits 0 without restart" {
  run "$BM/caddy-cert-hook.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no certificate yet"* ]]
  ! grep -q systemctl "$CALLS"
}

@test "first copy converts key to PKCS8, mode 600, restarts manager" {
  mkcert
  run "$BM/caddy-cert-hook.sh"
  [ "$status" -eq 0 ]
  head -1 "$QOD_TLS_DIR/privkey.pem" | grep -qx -- '-----BEGIN PRIVATE KEY-----'
  [ "$(stat -c %a "$QOD_TLS_DIR/privkey.pem")" = 600 ]
  [ "$(stat -c %a "$QOD_TLS_DIR/fullchain.pem")" = 600 ]
  cmp -s "$QOD_TLS_DIR/fullchain.pem" "$CADDY_CERT_DIR/$QOD_DEPLOY_DOMAIN.crt"
  grep -q "systemctl try-restart qod-manager.service" "$CALLS"
}

@test "second run with same cert is a no-op" {
  mkcert
  "$BM/caddy-cert-hook.sh"
  : >"$CALLS"
  run "$BM/caddy-cert-hook.sh"
  [[ "$output" == *"unchanged"* ]]
  ! grep -q systemctl "$CALLS"
}

@test "renewed cert triggers restart" {
  mkcert; "$BM/caddy-cert-hook.sh"; : >"$CALLS"
  mkcert
  run "$BM/caddy-cert-hook.sh"
  grep -q "systemctl try-restart qod-manager.service" "$CALLS"
}

@test "failed restart is retried on the next run" {
  mkcert
  stub systemctl 1
  run "$BM/caddy-cert-hook.sh"
  [ "$status" -ne 0 ]
  : >"$CALLS"
  sysctl_by_verb
  run "$BM/caddy-cert-hook.sh"
  [ "$status" -eq 0 ]
  grep -q "systemctl try-restart qod-manager.service" "$CALLS"
  : >"$CALLS"
  run "$BM/caddy-cert-hook.sh"
  [[ "$output" == *"unchanged"* ]]
  ! grep -q systemctl "$CALLS"
}

@test "mismatched cert and key are refused without touching dest" {
  mkcert
  openssl genrsa -traditional -out "$CADDY_CERT_DIR/$QOD_DEPLOY_DOMAIN.key" 2048 2>/dev/null
  run "$BM/caddy-cert-hook.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"do not match"* ]]
  [ ! -e "$QOD_TLS_DIR" ] || [ -z "$(ls -A "$QOD_TLS_DIR")" ]
  ! grep -q systemctl "$CALLS"
}

# systemctl stub answering by verb: is-enabled -> $SYS_ENABLED, is-failed -> $SYS_FAILED,
# start -> $SYS_START, anything else 0.
sysctl_by_verb() {
  cat >"$TMP/bin/systemctl" <<'EOS'
#!/usr/bin/env bash
echo "systemctl $*" >>"$CALLS"
for a in "$@"; do
  case "$a" in
    is-enabled) exit "${SYS_ENABLED:-0}" ;;
    is-failed) exit "${SYS_FAILED:-1}" ;;
    start) exit "${SYS_START:-0}" ;;
    reset-failed|try-restart) exit 0 ;;
  esac
done
exit 0
EOS
  chmod +x "$TMP/bin/systemctl"
}

@test "a failed manager (refused to boot without a certificate) is reset and started" {
  mkcert; sysctl_by_verb
  SYS_ENABLED=0 SYS_FAILED=0 run "$BM/caddy-cert-hook.sh"
  [ "$status" -eq 0 ]
  grep -q "systemctl reset-failed qod-manager.service" "$CALLS"
  grep -q "systemctl start qod-manager.service" "$CALLS"
  ! grep -q "try-restart" "$CALLS"
  [ "$(grep -n 'reset-failed' "$CALLS" | cut -d: -f1)" -lt "$(grep -n ' start ' "$CALLS" | cut -d: -f1)" ]
  [ -s "$QOD_TLS_DIR/.synced" ]
}

@test "a failed but disabled manager is not started, only try-restarted" {
  mkcert; sysctl_by_verb
  SYS_ENABLED=1 SYS_FAILED=0 run "$BM/caddy-cert-hook.sh"
  [ "$status" -eq 0 ]
  ! grep -q "reset-failed" "$CALLS"
  ! grep -qE "systemctl start " "$CALLS"
  grep -q "systemctl try-restart qod-manager.service" "$CALLS"
}

@test "a running manager is try-restarted" {
  mkcert; sysctl_by_verb
  SYS_ENABLED=0 SYS_FAILED=1 run "$BM/caddy-cert-hook.sh"
  [ "$status" -eq 0 ]
  ! grep -q "reset-failed" "$CALLS"
  grep -q "systemctl try-restart qod-manager.service" "$CALLS"
}

@test "a failed start leaves no stamp, so the next run retries" {
  mkcert; sysctl_by_verb
  SYS_ENABLED=0 SYS_FAILED=0 SYS_START=1 run "$BM/caddy-cert-hook.sh"
  [ "$status" -ne 0 ]
  [ ! -e "$QOD_TLS_DIR/.synced" ]
  : >"$CALLS"
  SYS_ENABLED=0 SYS_FAILED=0 SYS_START=0 run "$BM/caddy-cert-hook.sh"
  [ "$status" -eq 0 ]
  grep -q "systemctl start qod-manager.service" "$CALLS"
  [ -s "$QOD_TLS_DIR/.synced" ]
}

@test "header says hourly, matching the timer" {
  grep -q "OnUnitActiveSec=1h" "$BM/systemd/qod-cert-sync.timer"
  grep -q "hourly" "$BM/caddy-cert-hook.sh"
  ! grep -q "daily" "$BM/caddy-cert-hook.sh"
}
