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

@test "host scan: a grep that errors is an ERROR, not a pass" {
  printf '#!/usr/bin/env bash
exit 2
' >"$TMP/bin/grep"; chmod +x "$TMP/bin/grep"
  run bash "$BM/smoke/host-secret-scan.sh"
  [ "$status" -ne 0 ]
  [[ "$output" != *CLEAN* ]]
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
  printf '#!/usr/bin/env bash\nprintf ";; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1\\nqod.example.com. 60 IN AAAA 2001:db8::1\\n"\n' >"$TMP/bin/dig"
  chmod +x "$TMP/bin/nc" "$TMP/bin/dig"
  host() { echo "LISTEN 0 4096 0.0.0.0:443 0.0.0.0:*"; }
  X1_CLOSED=()
  run x1_ports; [ "$status" -ne 0 ]; [[ "$output" == *"AAAA record but 443 does not answer over IPv6"* ]]
  QOD_SMOKE_NO_IPV6=1 run x1_ports; [ "$status" -eq 0 ]; [[ "$output" == *"IPv6 not checked"* ]]
}

@test "x1: a resolver failure is a FAIL, not 'no AAAA'" {
  ws_setup
  printf '#!/usr/bin/env bash\nprintf ";; ->>HEADER<<- opcode: QUERY, status: SERVFAIL, id: 1\\n"\n' >"$TMP/bin/dig"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$TMP/bin/nc"; chmod +x "$TMP/bin/dig" "$TMP/bin/nc"
  host() { echo "LISTEN 0 4096 0.0.0.0:443 0.0.0.0:*"; }
  X1_CLOSED=()
  run x1_ports; [ "$status" -ne 0 ]; [[ "$output" == *"AAAA lookup"*"failed"* ]]
  printf '#!/usr/bin/env bash\nprintf ";; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1\\n"\n' >"$TMP/bin/dig"
  run x1_ports; [ "$status" -eq 0 ]; [[ "$output" == *"no AAAA record"* ]]
}

@test "listener_ports keeps public and wildcard listeners, drops loopback and link-local" {
  ws_setup
  run listener_ports <<'EOS'
LISTEN 0 4096 127.0.0.1:20900 0.0.0.0:*
LISTEN 0 4096 127.0.0.53%lo:53 0.0.0.0:*
LISTEN 0 4096 0.0.0.0:22 0.0.0.0:*
LISTEN 0 4096 *:443 *:*
LISTEN 0 4096 [::]:443 [::]:*
LISTEN 0 4096 [::1]:2019 [::]:*
LISTEN 0 4096 [fe80::1%eth0]:7000 [::]:*
LISTEN 0 4096 [::ffff:127.0.0.1]:8888 [::]:*
LISTEN 0 4096 10.1.2.3:21901 0.0.0.0:*
LISTEN 0 4096 [2001:db8::5]:9090 [::]:*
EOS
  [ "$output" = "$(printf '22\n443\n9090\n21901')" ]
}

@test "x1 probes every host listener outside the allowed set, including node ports" {
  ws_setup
  printf '#!/usr/bin/env bash\nport="${@: -1}"\ncase "$port" in 443|31338|9494|22|21950) exit 0 ;; *) exit 1 ;; esac\n' >"$TMP/bin/nc"
  printf '#!/usr/bin/env bash\nexit 1\n' >"$TMP/bin/dig"; chmod +x "$TMP/bin/nc" "$TMP/bin/dig"
  X1_CLOSED=(80); X1_LISTEN="22 443 21950"
  run x1_family 4; [ "$status" -ne 0 ]; [[ "$output" == *"port 21950 open, expected closed"* ]]
  X1_LISTEN="22 443"
  run x1_family 4; [ "$status" -eq 0 ]
}

@test "addr_class separates private, CGNAT and link-local from public" {
  ws_setup
  for a in 10.0.0.5 192.168.1.1 172.16.0.1 172.31.9.9 100.64.0.1 100.127.1.1 169.254.1.1 fd00::1 fe80::1 ::1; do
    [ "$(addr_class $a)" = private ] || { echo "$a"; false; }
  done
  for a in 8.8.8.8 172.32.0.1 100.128.0.1 100.63.0.1 2001:db8::1 51.68.1.1; do
    [ "$(addr_class $a)" = public ] || { echo "$a"; false; }
  done
}

@test "x4b: private-only resolution is a SKIP with the manual instruction, public is probed, unresolvable fails" {
  ws_setup
  R_QOD_PG_HOST=10.20.0.5 R_QOD_PG_PORT=20184
  run x4b_mode; [[ "$output" == "skip "*"authorised IPs equal the vRack subnet only, no public IPs"* ]]
  R_QOD_PG_HOST=51.68.1.1
  run x4b_mode; [ "$output" = run ]
  printf '#!/usr/bin/env bash\nexit 0\n' >"$TMP/bin/nc"; chmod +x "$TMP/bin/nc"
  run x4b_probe_public; [ "$status" -ne 0 ]; [[ "$output" == *"answers on public address"* ]]
  printf '#!/usr/bin/env bash\nexit 1\n' >"$TMP/bin/nc"
  run x4b_probe_public; [ "$status" -eq 0 ]
  R_QOD_PG_HOST=pg.invalid.example
  printf '#!/usr/bin/env bash\nexit 0\n' >"$TMP/bin/dig"; chmod +x "$TMP/bin/dig"
  run x4b_mode; [[ "$output" == "fail "*"does not resolve"* ]]
}

@test "x4b: QOD_SMOKE_PG_PUBLIC_HOST is probed even when the private name is private" {
  ws_setup
  R_QOD_PG_HOST=10.20.0.5 R_QOD_PG_PORT=20184 QOD_SMOKE_PG_PUBLIC_HOST=51.68.9.9
  run x4b_mode; [ "$output" = run ]
  printf '#!/usr/bin/env bash\nexit 0\n' >"$TMP/bin/nc"; chmod +x "$TMP/bin/nc"
  run x4b_probe_public; [ "$status" -ne 0 ]
}

@test "x4a needs both preflight PASS lines" {
  ws_setup
  host() { printf 'PASS pg_tls\nPASS pg_cleartext_refused\n'; }
  run x4a_pg_tls; [ "$status" -eq 0 ]
  host() { printf 'PASS pg_tls\nFAIL pg_cleartext_refused: x\n'; }
  run x4a_pg_tls; [ "$status" -ne 0 ]
}

@test "x5 removes row 99 when the analyst INSERT unexpectedly succeeds" {
  ws_setup
  sql_as() { return 0; }
  sql_admin() { echo "$*" >>"$CALLS"; }
  run x5_rbac; [ "$status" -ne 0 ]; [[ "$output" == *"INSERT succeeded"* ]]
  grep -q "DELETE FROM tpch1.region WHERE r_regionkey = 99" "$CALLS"
}

@test "x3 refuses LibreSSL with a clear message" {
  ws_setup
  printf '#!/usr/bin/env bash\necho "LibreSSL 3.3.6"\n' >"$TMP/bin/openssl"; chmod +x "$TMP/bin/openssl"
  QOD_SMOKE_OPENSSL="" PATH="$TMP/bin:/usr/bin:/bin" run find_openssl
  [ "$status" -ne 0 ]
  [[ "$output" == *"OpenSSL 1.1.1 or 3.x"* ]]
}

@test "x7 repo scan: clean passes, leak in a file fails, and the secret never appears in any git argv" {
  command -v git >/dev/null || skip "git not in the test image"
  ws_setup
  real="$(command -v git)"
  printf '#!/usr/bin/env bash\necho "git $*" >>"%s"\nexec "%s" "$@"\n' "$CALLS" "$real" >"$TMP/bin/git"; chmod +x "$TMP/bin/git"
  R_QOD_PG_PASSWORD=pgpass-1234567; R_QOD_API_KEY=apikey-abcdefgh; R_QOD_ADMIN_USERNAME=admin
  git init -q "$TMP/repo"; echo hello >"$TMP/repo/a.txt"
  HERE="$TMP/repo"
  run x7_repo_scan; [ "$status" -eq 0 ]
  echo "x pgpass-1234567 y" >"$TMP/repo/leak.txt"   # untracked file counts too
  run x7_repo_scan; [ "$status" -ne 0 ]; [[ "$output" == *"LEAK repo"* ]]
  [[ "$output" != *pgpass-1234567* ]]
  [ -s "$CALLS" ]
  ! grep -qE 'pgpass-1234567|apikey-abcdefgh' "$CALLS"
}

@test "x7 repo scan: a secret committed then removed is found in history" {
  command -v git >/dev/null || skip "git not in the test image"
  ws_setup
  R_QOD_PG_PASSWORD=pgpass-1234567
  git init -q "$TMP/repo"; cd "$TMP/repo"
  git config user.email t@t; git config user.name t
  echo "pw pgpass-1234567" >f.txt; git add f.txt; git commit -qm one
  echo clean >f.txt; git commit -qam two
  HERE="$TMP/repo"
  run x7_repo_scan; [ "$status" -ne 0 ]; [[ "$output" == *"LEAK repo history"* ]]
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

# x2 curl stub: path -> "CODE BODY" from $X2_MAP (lines "path|code|body"); default 404 html.
# Logs argv; exits $X2_CURL_RC_<n> never: a path listed with code "fail" makes curl exit 7.
x2_setup() {
  ws_setup
  printf '#!/usr/bin/env bash\nexit 1\n' >"$TMP/bin/nc"
  cat >"$TMP/bin/curl" <<'EOS'
#!/usr/bin/env bash
echo "curl $*" >>"$CALLS"
url="${@: -1}"; path="/${url#https://*/}"
fmt=""; outf=""; prev=""
for a in "$@"; do [ "$prev" = -w ] && fmt="$a"; [ "$prev" = -o ] && outf="$a"; prev="$a"; done
code=404; body="<html>not found</html>"
while IFS='|' read -r p c b; do
  [ -n "$p" ] || continue
  if [ "$p" = "$path" ]; then code="$c"; body="$b"; fi
done <<<"${X2_MAP:-}"
[ "$code" = fail ] && exit 7
if [ -n "$outf" ]; then printf '%b' "$body" >"$outf"; else printf '%b' "$body"; fi
w="${fmt//%\{http_code\}/$code}"; printf '%b' "$w"
EOS
  chmod +x "$TMP/bin/nc" "$TMP/bin/curl"
  host() { echo "${X2_LOOPBACK_TYPES:-12}"; }
}

@test "x2 passes when every variant is blocked and the loopback marker is confirmed" {
  x2_setup
  export X2_MAP='/METRICS|200|<html>qod ui</html>'
  run x2_metrics
  [ "$status" -eq 0 ]
  for p in //metrics /METRICS /Metrics /%6Detrics /metrics/ '/metrics?x=1'; do
    grep -qF -- "--path-as-is" "$CALLS"
    grep -qF "https://qod.example.com$p" "$CALLS" || { echo "not probed: $p"; false; }
  done
}

@test "x2 fails when a variant serves metrics content, even with another status" {
  x2_setup
  export X2_MAP='//metrics|200|# HELP qod_up up\n# TYPE qod_up gauge\nqod_up 1'
  run x2_metrics
  [ "$status" -ne 0 ]
  [[ "$output" == *"//metrics"*"metrics content"* ]]
  export X2_MAP='/%6Detrics|403|# TYPE qod_up gauge'
  run x2_metrics
  [ "$status" -ne 0 ]
  [[ "$output" == *"/%6Detrics"*"metrics content"* ]]
}

@test "x2 still requires a 404 on the canonical paths" {
  x2_setup
  export X2_MAP='/metrics/anything|200|<html>ui</html>'
  run x2_metrics
  [ "$status" -ne 0 ]
  [[ "$output" == *"/metrics/anything returned '200'"* ]]
}

@test "x2 fails when a variant cannot be fetched, never a vacuous pass" {
  x2_setup
  export X2_MAP='/Metrics|fail|'
  run x2_metrics
  [ "$status" -ne 0 ]
  [[ "$output" == *"/Metrics"* ]]
}

@test "x2 fails when the loopback /metrics does not show the marker it looks for" {
  x2_setup
  X2_LOOPBACK_TYPES=0
  run x2_metrics
  [ "$status" -ne 0 ]
  [[ "$output" == *"loopback"* ]]
}
