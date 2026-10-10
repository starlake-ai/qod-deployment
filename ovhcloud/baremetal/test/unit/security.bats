load helpers
setup() {
  setup_common
  export QOD_ENV_FILE="$TMP/qod.env" QOD_BIN="$TMP/bin/qod"
  cat >"$QOD_ENV_FILE" <<'EOS'
# comment
QOD_PG_PASSWORD=pgpass-1234567
QOD_API_KEY="apikey-abcdefgh"
QOD_SESSION_JWT_SECRET=jwtsecret-xyz789
QOD_ADMIN_USERNAME=admin
QOD_PG_PORT=5432
EOS
  # clean fakes
  printf '#!/usr/bin/env bash\necho "/usr/bin/foo --flag"\necho "postgres: x"\n' >"$TMP/bin/ps"
  printf '#!/usr/bin/env bash\necho "Oct 10 qod-manager started"\n' >"$TMP/bin/journalctl"
  cat >"$TMP/bin/qod" <<'EOS'
#!/usr/bin/env bash
case "$*" in
  *"tenant list"*) echo '[{"name":"demo"}]' ;;
  *"database list"*) echo '[{"name":"demo_tpch","initSql":"SET threads=4;"}]' ;;
  *"pool list"*) echo '[{"name":"bi","initSql":""}]' ;;
esac
EOS
  chmod +x "$TMP/bin/ps" "$TMP/bin/journalctl" "$TMP/bin/qod"
}
teardown() { teardown_common; }

@test "host scan: CLEAN on a clean host" {
  run bash "$BM/smoke/host-secret-scan.sh"
  [ "$status" -eq 0 ]
  [ "$output" = CLEAN ]
}

@test "host scan: secret in a process argument is a LEAK ps" {
  printf '#!/usr/bin/env bash\necho "psql password=pgpass-1234567"\n' >"$TMP/bin/ps"
  run bash "$BM/smoke/host-secret-scan.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"LEAK ps"* ]]
  [[ "$output" != *CLEAN* ]]
}

@test "host scan: secret in the journal is a LEAK journald" {
  printf '#!/usr/bin/env bash\necho "login with jwtsecret-xyz789 ok"\n' >"$TMP/bin/journalctl"
  run bash "$BM/smoke/host-secret-scan.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"LEAK journald"* ]]
}

@test "host scan: secret in a database initSql is a LEAK initSql" {
  cat >"$TMP/bin/qod" <<'EOS'
#!/usr/bin/env bash
case "$*" in
  *"tenant list"*) echo '{"tenants":[{"name":"demo"}]}' ;;
  *"database list"*) echo '[{"name":"d","initSql":"CREATE SECRET s (KEY apikey-abcdefgh);"}]' ;;
  *"pool list"*) echo '[]' ;;
esac
EOS
  run bash "$BM/smoke/host-secret-scan.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"LEAK initSql"* ]]
}

@test "host scan: secret in a pool initSql is a LEAK initSql" {
  cat >"$TMP/bin/qod" <<'EOS'
#!/usr/bin/env bash
case "$*" in
  *"tenant list"*) echo '[{"name":"demo"}]' ;;
  *"database list"*) echo '[]' ;;
  *"pool list"*) echo '[{"name":"bi","initSql":"-- pgpass-1234567"}]' ;;
esac
EOS
  run bash "$BM/smoke/host-secret-scan.sh"
  [[ "$output" == *"LEAK initSql"* ]]
}

@test "host scan: never prints a secret value, even when everything leaks" {
  printf '#!/usr/bin/env bash\necho "pgpass-1234567 apikey-abcdefgh jwtsecret-xyz789"\n' | tee "$TMP/bin/ps" >"$TMP/bin/journalctl"
  run bash "$BM/smoke/host-secret-scan.sh"
  [[ "$output" == *"LEAK ps"* && "$output" == *"LEAK journald"* ]]
  [[ "$output" != *pgpass-1234567* ]]
  [[ "$output" != *apikey-abcdefgh* ]]
  [[ "$output" != *jwtsecret-xyz789* ]]
}

@test "host scan: a failing qod is an ERROR, never CLEAN" {
  printf '#!/usr/bin/env bash\nexit 1\n' >"$TMP/bin/qod"
  run bash "$BM/smoke/host-secret-scan.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"ERROR tenant list failed"* ]]
  [[ "$output" != *CLEAN* ]]
}

@test "host scan: a failing journalctl is an ERROR, never CLEAN" {
  printf '#!/usr/bin/env bash\nexit 1\n' >"$TMP/bin/journalctl"
  run bash "$BM/smoke/host-secret-scan.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"ERROR journalctl failed"* ]]
}

@test "host scan: no tenants listed is an ERROR" {
  printf '#!/usr/bin/env bash\necho "[]"\n' >"$TMP/bin/qod"
  run bash "$BM/smoke/host-secret-scan.sh"
  [[ "$output" == *"ERROR no tenants listed"* ]]
}

@test "host scan: short secret values are reported, not scanned, and not printed" {
  printf 'QOD_ADMIN_PASSWORD=short\n' >>"$QOD_ENV_FILE"
  run bash "$BM/smoke/host-secret-scan.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"INFO 1 secret value(s) shorter than 8"* ]]
  [[ "$output" != *short$'\n'* ]]
  [[ "$output" == *CLEAN ]]
}

@test "host scan: an env file without secrets is an ERROR (no vacuous pass)" {
  printf 'QOD_ADMIN_USERNAME=admin\n' >"$QOD_ENV_FILE"
  run bash "$BM/smoke/host-secret-scan.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"ERROR no secret values"* ]]
}

# ---- workstation side ----
ws_setup() {
  . "$BM/smoke/lib.sh"; . "$BM/smoke/security.sh"
  QOD_SMOKE_DOMAIN=qod.example.com
}

@test "x6 passes on the v0.9.11 encryption refusal and fails on other errors or acceptance" {
  ws_setup
  mgmt() {
    case "$*" in
      *"database create"*) echo "error: 400 invalid: this deployment requires encryption at rest (QOD_REQUIRE_ENCRYPTION): pass encrypted=true" >&2; return 1 ;;
      *"database list"*) echo '[{"name":"demo_tpch"}]' ;;
    esac
  }
  run x6_encryption_required; [ "$status" -eq 0 ]
  mgmt() { case "$*" in *"database create"*) echo "error: 409 conflict: exists" >&2; return 1 ;; esac; }
  run x6_encryption_required; [ "$status" -ne 0 ]; [[ "$output" == *"another reason"* ]]
  mgmt() { echo "$*" >>"$CALLS"; return 0; }
  run x6_encryption_required; [ "$status" -ne 0 ]; [[ "$output" == *"accepted"* ]]
  grep -q -- "database delete --tenant demo --name demo_plaincheck --purge-managed-data" "$CALLS"
}

@test "x6 fails when the refused create left a database behind" {
  ws_setup
  mgmt() {
    case "$*" in
      *"database create"*) echo "error: 400 invalid: this deployment requires encryption at rest (QOD_REQUIRE_ENCRYPTION): x" >&2; return 1 ;;
      *"database list"*) echo '[{"name":"demo_plaincheck"}]' ;;
    esac
  }
  run x6_encryption_required; [ "$status" -ne 0 ]; [[ "$output" == *"left database"* ]]
}

@test "x1 fails on an open forbidden port and on a closed required one, ignores 22" {
  ws_setup
  cat >"$TMP/bin/nc" <<'EOS'
#!/usr/bin/env bash
port="${@: -1}"
case "$port" in 443|31338|9494|22) exit 0 ;; *) exit 1 ;; esac
EOS
  chmod +x "$TMP/bin/nc"
  run x1_family 4; [ "$status" -eq 0 ]; [[ "$output" == *"INFO IPv4 port 22 answers"* ]]
  cat >"$TMP/bin/nc" <<'EOS'
#!/usr/bin/env bash
port="${@: -1}"
case "$port" in 443|31338|20900) exit 0 ;; *) exit 1 ;; esac
EOS
  run x1_family 4; [ "$status" -ne 0 ]
  [[ "$output" == *"port 9494 closed"* && "$output" == *"port 20900 open"* ]]
}

@test "x1 fails when AAAA exists but IPv6 is unreachable, unless acknowledged" {
  ws_setup
  printf '#!/usr/bin/env bash\ncase "$*" in *-6*) exit 1 ;; *) exit 0 ;; esac\n' >"$TMP/bin/nc"
  printf '#!/usr/bin/env bash\necho 2001:db8::1\n' >"$TMP/bin/dig"
  chmod +x "$TMP/bin/nc" "$TMP/bin/dig"
  X1_CLOSED=()
  run x1_ports; [ "$status" -ne 0 ]; [[ "$output" == *"AAAA record but 443 does not answer over IPv6"* ]]
  QOD_SMOKE_NO_IPV6=1 run x1_ports; [ "$status" -eq 0 ]; [[ "$output" == *"IPv6 not checked"* ]]
}

@test "x3 refuses LibreSSL with a clear message" {
  ws_setup
  printf '#!/usr/bin/env bash\necho "LibreSSL 3.3.6"\n' >"$TMP/bin/openssl"; chmod +x "$TMP/bin/openssl"
  QOD_SMOKE_OPENSSL="" PATH="$TMP/bin:/usr/bin:/bin" run find_openssl
  [ "$status" -ne 0 ]
  [[ "$output" == *"OpenSSL 1.1.1 or 3.x"* ]]
}

@test "x7 repo scan: clean repo passes, a leaked secret fails, and the secret never reaches argv" {
  command -v git >/dev/null || skip "git not in the test image"
  ws_setup
  R_QOD_PG_PASSWORD=pgpass-1234567; R_QOD_API_KEY=apikey-abcdefgh; R_QOD_ADMIN_USERNAME=admin
  git init -q "$TMP/repo"; echo hello >"$TMP/repo/a.txt"
  HERE="$TMP/repo"
  run x7_repo_scan; [ "$status" -eq 0 ]
  echo "x pgpass-1234567 y" >"$TMP/repo/leak.txt"   # untracked file counts too
  run x7_repo_scan; [ "$status" -ne 0 ]; [[ "$output" == *"LEAK repo"* ]]
  [[ "$output" != *pgpass-1234567* ]]
}

@test "x7 repo scan: no secrets fetched is a failure, not a pass" {
  command -v git >/dev/null || skip "git not in the test image"
  ws_setup
  git init -q "$TMP/repo"; HERE="$TMP/repo"
  run x7_repo_scan; [ "$status" -ne 0 ]; [[ "$output" == *vacuous* ]]
}

@test "x7 fails when the host scan reports a leak and passes INFO through" {
  ws_setup
  HERE="$BM"
  host() { cat >/dev/null; printf 'INFO 1 short\nLEAK ps\n'; return 1; }
  run x7_secrets; [ "$status" -ne 0 ]; [[ "$output" == *"LEAK ps"* ]]
}
