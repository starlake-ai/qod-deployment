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

@test "versioning check fails when the s3 call itself fails" {
  s3api() { echo "AccessDenied"; return 255; }
  run check_managed_versioning_off
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot read bucket versioning"* ]]
}

@test "suspended versioning fails, empty object passes" {
  s3api() { echo '{"Status": "Suspended"}'; }
  run check_managed_versioning_off
  [ "$status" -eq 1 ]
  s3api() { echo '{}'; }
  run check_managed_versioning_off
  [ "$status" -eq 0 ]
}

@test "fastdisk fails when the device cannot be resolved" {
  stub findmnt 0 ""
  run check_fastdisk
  [ "$status" -eq 1 ]
}

@test "tls check rejects a key that does not match the cert" {
  export PROXY_TLS_CERT_CHAIN="$TMP/c.pem" PROXY_TLS_PRIVATE_KEY="$TMP/k.pem"
  openssl req -x509 -newkey rsa:2048 -nodes -subj "/CN=qod.example.com" -days 2 \
    -keyout "$TMP/k.pem" -out "$TMP/c.pem" 2>/dev/null
  openssl genpkey -algorithm RSA -out "$TMP/other.pem" 2>/dev/null
  cp "$TMP/other.pem" "$TMP/k.pem"
  run check_tls_files
  [ "$status" -eq 1 ]
  [[ "$output" == *"does not match"* ]]
}

@test "java 17 fails, java 21 and 1.8 forms are parsed" {
  stub java 0 ""
  printf '#!/usr/bin/env bash\necho %s >&2\n' "'openjdk version \"17.0.2\" 2022'" >"$TMP/bin/java"
  run check_java; [ "$status" -eq 1 ]
  printf '#!/usr/bin/env bash\necho %s >&2\n' "'openjdk version \"21.0.4\" 2024'" >"$TMP/bin/java"
  run check_java; [ "$status" -eq 0 ]
  printf '#!/usr/bin/env bash\necho %s >&2\n' "'java version \"1.8.0_292\"'" >"$TMP/bin/java"
  run check_java; [ "$status" -eq 1 ]
}

@test "run_check output for a failing pg check does not leak the password" {
  stub psql 2 "boom"
  run run_check pg_tls check_pg_tls
  [[ "$output" == FAIL* ]]
  [[ "$output" != *"$QOD_PG_PASSWORD"* ]]
}

@test "boot mode exits 78 when a lib is missing" {
  mkdir -p "$TMP/x"; cp "$BM/preflight.sh" "$TMP/x/"
  run "$TMP/x/preflight.sh" --boot
  [ "$status" -eq 78 ]
}

# psql stub that answers per dbname= in the conninfo: databases listed in $PG_OK_DBS connect.
pg_by_db() {
  cat >"$TMP/bin/psql" <<'EOS'
#!/usr/bin/env bash
echo "psql $*" >>"$CALLS"
db="$(printf '%s\n' "$*" | sed -n 's/.*dbname=\([^ ]*\).*/\1/p')"
case " $PG_OK_DBS " in *" $db "*) echo 1; exit 0 ;; esac
echo "psql: error: FATAL:  database \"$db\" does not exist" >&2; exit 2
EOS
  chmod +x "$TMP/bin/psql"
}

@test "pg admin db: postgres reachable passes and is always probed" {
  pg_by_db; export PG_OK_DBS="postgres"
  unset QOD_PG_ADMIN_DB PG_ADMIN_DB
  run check_pg_admin_db
  [ "$status" -eq 0 ]
  grep -q "dbname=postgres " "$CALLS"
  ! grep -q "$QOD_PG_PASSWORD" "$CALLS"
}

@test "pg admin db: a missing postgres database fails with the remedy" {
  pg_by_db; export PG_OK_DBS="defaultdb"
  unset QOD_PG_ADMIN_DB PG_ADMIN_DB
  run check_pg_admin_db
  [ "$status" -eq 1 ]
  [[ "$output" == *"database 'postgres'"* ]]
  [[ "$output" == *"CREATE DATABASE postgres;"* ]]
  [[ "$output" == *"issue"* ]]
  [[ "$output" != *"$QOD_PG_PASSWORD"* ]]
}

@test "pg admin db: QOD_PG_ADMIN_DB and PG_ADMIN_DB are probed too, postgres still required" {
  pg_by_db; export PG_OK_DBS="postgres maint"
  export QOD_PG_ADMIN_DB=maint PG_ADMIN_DB=other
  run check_pg_admin_db
  [ "$status" -eq 1 ]
  grep -q "dbname=maint " "$CALLS"
  grep -q "dbname=other " "$CALLS"
  [[ "$output" == *"database 'other' (PG_ADMIN_DB)"* ]]
  export PG_OK_DBS="maint other"
  run check_pg_admin_db
  [ "$status" -eq 1 ]
  [[ "$output" == *"database 'postgres'"* ]]
  export PG_OK_DBS="postgres maint other"
  run check_pg_admin_db
  [ "$status" -eq 0 ]
}

@test "pg admin db: a name that is not a plain identifier is refused without connecting" {
  pg_by_db; export PG_OK_DBS="postgres"
  export PG_ADMIN_DB="x sslmode=disable"
  run check_pg_admin_db
  [ "$status" -eq 1 ]
  [[ "$output" == *"PG_ADMIN_DB"* ]]
  ! grep -q "sslmode=disable" "$CALLS"
}

@test "full mode runs the pg admin db check" {
  grep -q "run_check pg_admin_db check_pg_admin_db" "$BM/preflight.sh"
}

# mk_tls DAYS: self-signed PKCS8 pair for qod.example.com valid DAYS days, exported as the TLS env.
mk_tls() {
  export PROXY_TLS_CERT_CHAIN="$TMP/c.pem" PROXY_TLS_PRIVATE_KEY="$TMP/k.pem"
  openssl req -x509 -newkey rsa:2048 -nodes -subj "/CN=qod.example.com" -days "$1" \
    -keyout "$TMP/k.pem" -out "$TMP/c.pem" 2>/dev/null
}
# mk_expired_tls: same, but notAfter is in 2020 (openssl ca accepts explicit dates).
mk_expired_tls() {
  export PROXY_TLS_CERT_CHAIN="$TMP/c.pem" PROXY_TLS_PRIVATE_KEY="$TMP/k.pem"
  local ca="$TMP/ca"; mkdir -p "$ca"; : >"$ca/index.txt"; echo 01 >"$ca/serial"
  printf '[ca]\ndefault_ca=d\n[d]\ndir=%s\ndatabase=%s/index.txt\nserial=%s/serial\nnew_certs_dir=%s\ndefault_md=sha256\npolicy=p\n[p]\ncommonName=supplied\n' \
    "$ca" "$ca" "$ca" "$ca" >"$ca/ca.cnf"
  openssl req -new -newkey rsa:2048 -nodes -subj "/CN=qod.example.com" -keyout "$TMP/k.pem" -out "$ca/r.csr" 2>/dev/null
  openssl ca -batch -notext -config "$ca/ca.cnf" -selfsign -keyfile "$TMP/k.pem" -in "$ca/r.csr" \
    -out "$TMP/c.pem" -startdate 20200101000000Z -enddate 20200102000000Z >/dev/null 2>&1
}

@test "boot mode: a certificate expiring within 24h is a WARN, the manager still starts" {
  mk_tls 1
  run "$BM/preflight.sh" --boot
  [ "$status" -eq 0 ]
  [[ "$output" == *"WARN"*"expires within 24h"* ]]
  [[ "$output" == *"PASS tls_files"* ]]
}

@test "boot mode: an expired certificate is refused with 78" {
  mk_expired_tls
  run "$BM/preflight.sh" --boot
  [ "$status" -eq 78 ]
  [[ "$output" == *"FAIL tls_files"*"expired"* ]]
}

@test "boot mode: a missing or mismatched certificate is still refused with 78" {
  export PROXY_TLS_CERT_CHAIN="$TMP/none.pem" PROXY_TLS_PRIVATE_KEY="$TMP/none.key"
  run "$BM/preflight.sh" --boot
  [ "$status" -eq 78 ]
  mk_tls 30
  openssl genpkey -algorithm RSA -out "$TMP/k.pem" 2>/dev/null
  run "$BM/preflight.sh" --boot
  [ "$status" -eq 78 ]
  [[ "$output" == *"does not match"* ]]
}

@test "full mode: a certificate expiring within 24h still fails" {
  mk_tls 1
  run check_tls_files
  [ "$status" -eq 1 ]
  [[ "$output" == *"expires within 24h"* ]]
  mk_tls 30
  run check_tls_files
  [ "$status" -eq 0 ]
}
