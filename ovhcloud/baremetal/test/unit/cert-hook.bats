load helpers
setup() {
  setup_common
  export QOD_DEPLOY_DOMAIN=qod.example.com
  export CADDY_CERT_DIR="$TMP/caddy/$QOD_DEPLOY_DOMAIN" QOD_TLS_DIR="$TMP/tls" QOD_TLS_OWNER=root:root
  mkdir -p "$CADDY_CERT_DIR"
  stub systemctl 0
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
  stub systemctl 0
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
