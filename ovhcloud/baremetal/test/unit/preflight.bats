load helpers
setup() {
  setup_common
  . "$BM/lib/common.sh"
  load_env_file "$BM/test/fixtures/qod.env.valid"
  PREFLIGHT_SOURCE_ONLY=1 . "$BM/preflight.sh"
  set +u
}
teardown() { teardown_common; }

@test "pg TLS check passes when pg_stat_ssl says t" {
  stub psql 0 "t"
  run check_pg_tls
  [ "$status" -eq 0 ]
  grep -q "sslmode=require" "$CALLS"
  ! grep -q "$QOD_PG_PASSWORD" "$CALLS"
}

@test "cleartext check fails if the server accepts sslmode=disable" {
  stub psql 0 "1"
  run check_pg_cleartext_refused
  [ "$status" -eq 1 ]
  [[ "$output" == *"accepted a cleartext connection"* ]]
}

@test "createdb check reads rolcreatedb" {
  stub psql 0 "f"
  run check_pg_createdb
  [ "$status" -eq 1 ]
  [[ "$output" == *"lacks CREATEDB"* ]]
}

@test "managed bucket with versioning enabled fails" {
  s3api() { echo '{"Status": "Enabled"}'; }
  run check_managed_versioning_off
  [ "$status" -eq 1 ]
  [[ "$output" == *"versioning is Enabled"* ]]
}

@test "managed bucket never versioned passes" {
  s3api() { echo ''; }
  run check_managed_versioning_off
  [ "$status" -eq 0 ]
}

@test "dns must resolve to this host" {
  stub getent 0 "198.51.100.7    STREAM qod.example.com"
  host_public_ip() { echo 198.51.100.9; }
  run check_dns
  [ "$status" -eq 1 ]
  [[ "$output" == *"resolves to 198.51.100.7, this host is 198.51.100.9"* ]]
}

@test "busy manager port fails unless the manager owns it" {
  stub ss 0 'LISTEN 0 50 127.0.0.1:20900 0.0.0.0:* users:(("nc",pid=1,fd=3))'
  stub systemctl 3
  run check_ports_free
  [ "$status" -eq 1 ]
  [[ "$output" == *"20900 is already in use"* ]]
}

@test "tls files must exist and key must be PKCS8" {
  export PROXY_TLS_CERT_CHAIN="$TMP/c.pem" PROXY_TLS_PRIVATE_KEY="$TMP/k.pem"
  run check_tls_files
  [ "$status" -eq 1 ]
  openssl req -x509 -newkey rsa:2048 -nodes -subj "/CN=qod.example.com" -days 2 \
    -keyout "$TMP/k8.pem" -out "$TMP/c.pem" 2>/dev/null
  openssl rsa -in "$TMP/k8.pem" -traditional -out "$TMP/k.pem" 2>/dev/null
  run check_tls_files
  [[ "$output" == *"not PKCS8"* ]]
  openssl pkey -in "$TMP/k.pem" -out "$TMP/k.pem.8" && mv "$TMP/k.pem.8" "$TMP/k.pem"
  run check_tls_files
  [ "$status" -eq 0 ]
}

@test "boot mode exits 78 on invalid env" {
  export QOD_ACL_ENABLED=false
  run "$BM/preflight.sh" --boot
  [ "$status" -eq 78 ]
  [[ "$output" == *"QOD_ACL_ENABLED must be true"* ]]
}
