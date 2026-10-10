load helpers
setup() {
  setup_common
  . "$BM/smoke/lib.sh"; . "$BM/smoke/clients.sh"
  HERE="$BM"; QOD_SMOKE_DOMAIN=qod.test
  R_QOD_DEMO_ANALYST_PASSWORD='pw-S3cr3t&x'
  export XDG_CACHE_HOME="$TMP/cache"
  FAILS=0 ONLY=""
  # curl stub: logs argv, the content of every -H @file, and stdin; replies by URL and body.
  cat >"$TMP/bin/curl" <<'EOS'
#!/usr/bin/env bash
echo "curl $*" >>"$CALLS"
url="" prev=""
for a in "$@"; do
  case "$prev" in -H) case "$a" in @*) f="${a#@}"; { stat -c '%a' "$f" 2>/dev/null || stat -f '%Lp' "$f"; cat "$f"; } >>"$CALLS.hdr" ;; esac ;; esac
  case "$a" in https://*) url="$a" ;; esac
  prev="$a"
done
body="$(cat)"
printf '%s\n' "$body" >>"$CALLS.body"
case "$url" in
  */api/auth/login) printf '{"token":"SESSION-TOK","username":"alice"}' ;;
  */api/auth/pat/create) printf '{"id":"PAT-ID-7","name":"smoke-mcp","token":"PAT-TOK-XYZ"}' ;;
  */api/auth/logout) printf '{}' ;;
  */api/auth/pat/revoke) [ -z "${REVOKE_FAIL:-}" ] || exit 22; printf '{"status":"ok"}' ;;
  */mcp)
    case "$body" in
      *DELETE*) if [ -n "${DELETE_OK:-}" ]; then echo '{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"{}"}],"isError":false}}'
                else echo '{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"access denied: user:alice lacks grants on demo_tpch.tpch1.region:delete"}],"isError":true}}'; fi ;;
      *) txt="{\"columns\":[],\"rows\":${ROWS:-[[6],[7]]},\"truncated\":false}"
         jq -cn --arg t "$txt" '{jsonrpc:"2.0",id:1,result:{content:[{type:"text",text:$t}],isError:false}}' ;;
    esac ;;
  *) exit 22 ;;
esac
EOS
  chmod +x "$TMP/bin/curl"
  : >"$CALLS.hdr"; : >"$CALLS.body"
}
teardown() { teardown_common; }

@test "urlenc percent-encodes reserved and non-ASCII bytes" {
  [ "$(urlenc "a b&c=d%'")" = "a%20b%26c%3Dd%25%27" ]
  [ "$(urlenc "é")" = "%C3%A9" ]
  [ "$(urlenc "Az09.~_-")" = "Az09.~_-" ]
}

@test "sql_quote doubles single quotes" {
  [ "$(sql_quote "o'k")" = "o''k" ]
}

@test "duckdb script attaches quack:<domain>:9494 with an encoded token and a literal-safe quote" {
  run duckdb_attach_sql qod.test demo bi alice "p'w&x=" tpch1
  [[ "$output" == *"INSTALL quack;"* ]]
  [[ "$output" == *"LOAD quack;"* ]]
  [[ "$output" == *"ATTACH 'quack:qod.test:9494' AS qod (TYPE quack, TOKEN 'tenant=demo&pool=bi&user=alice&password=p%27w%26x%3D');"* ]]
  [[ "$output" == *"FROM qod.tpch1.customer c JOIN local_nations"* ]]
}

@test "C3 fails, not passes, when the duckdb CLI is missing" {
  PATH="$TMP/nobin" run c3_duckdb_attach
  [ "$status" -ne 0 ]
  [[ "$output" == *"needs 'duckdb'"* ]]
}

@test "C1 and C2 fail with a reason when uv or java is missing" {
  PATH="$TMP/nobin" run c1_adbc
  [ "$status" -ne 0 ]; [[ "$output" == *"needs 'uv'"* ]]
  PATH="$TMP/nobin" run c2_jdbc
  [ "$status" -ne 0 ]; [[ "$output" == *"needs 'java'"* ]]
}

@test "C1 and C2 fail when the analyst password is not in qod.env" {
  R_QOD_DEMO_ANALYST_PASSWORD=""
  printf '#!/bin/sh\n' >"$TMP/bin/uv"; printf '#!/bin/sh\n' >"$TMP/bin/java"; chmod +x "$TMP/bin/uv" "$TMP/bin/java"
  run c1_adbc; [ "$status" -ne 0 ]; [[ "$output" == *QOD_DEMO_ANALYST_PASSWORD* ]]
  run c2_jdbc; [ "$status" -ne 0 ]
}

@test "java_major reads 1.8 and 17+ version strings" {
  printf '#!/bin/sh\necho "openjdk version \\"21.0.11\\" 2026-04-21 LTS" >&2\n' >"$TMP/bin/java"; chmod +x "$TMP/bin/java"
  [ "$(java_major)" = 21 ]
  printf '#!/bin/sh\necho "java version \\"1.8.0_392\\"" >&2\n' >"$TMP/bin/java"
  [ "$(java_major)" = 8 ]
  printf '#!/bin/sh\necho "openjdk version \\"17\\" 2021-09-14" >&2\n' >"$TMP/bin/java"
  [ "$(java_major)" = 17 ]
}

@test "C2 refuses Java 11" {
  printf '#!/bin/sh\necho "openjdk version \\"11.0.2\\"" >&2\n' >"$TMP/bin/java"; chmod +x "$TMP/bin/java"
  run c2_jdbc
  [ "$status" -ne 0 ]; [[ "$output" == *"Java 17+"* ]]
}

@test "jdbc jar with a wrong checksum is rejected and not cached" {
  printf '#!/bin/sh\nout=""; p=""; for a in "$@"; do [ "$p" = -o ] && out="$a"; p="$a"; done; echo junk >"$out"\n' >"$TMP/bin/curl"
  run jdbc_fetch_jar
  [ "$status" -ne 0 ]; [[ "$output" == *"checksum mismatch"* ]]
  [ ! -e "$JDBC_JAR" ]
  ! ls "$JDBC_JAR".part.* 2>/dev/null
}

@test "a cached jar with the right checksum is used without any download" {
  mkdir -p "$(dirname "$JDBC_JAR")"; echo fake >"$JDBC_JAR"
  JDBC_DRIVER_SHA256="$(sha256_of "$JDBC_JAR")"
  run jdbc_fetch_jar
  [ "$status" -eq 0 ]
  [ ! -s "$CALLS" ]
}

@test "mcp parsers: first column, error flag, error text" {
  ok='{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"{\"rows\":[[6],[7]]}"}],"isError":false}}'
  bad='{"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"access denied: x"}],"isError":true}}'
  rpc='{"jsonrpc":"2.0","id":1,"error":{"code":-32602,"message":"unknown tool"}}'
  [ "$(mcp_first_column <<<"$ok")" = "6,7" ]
  run mcp_is_error <<<"$ok";  [ "$status" -eq 1 ]
  run mcp_is_error <<<"$bad"; [ "$status" -eq 0 ]
  run mcp_is_error <<<"$rpc"; [ "$status" -eq 2 ]
  run mcp_is_error <<<"not json"; [ "$status" -eq 2 ]
  [ "$(mcp_error_text <<<"$bad")" = "access denied: x" ]
}

@test "login, PAT create, revoke and mcp_call keep every secret off curl's argv" {
  s="$(login_session alice "$R_QOD_DEMO_ANALYST_PASSWORD" demo)"
  [ "$s" = SESSION-TOK ]
  line="$(pat_create "$s" smoke-mcp)"
  [ "$line" = "PAT-ID-7 PAT-TOK-XYZ" ]
  pat_revoke "$s" PAT-ID-7
  hf="$(hdr_file Authorization "Bearer PAT-TOK-XYZ")"
  [ "$(stat -c '%a' "$hf" 2>/dev/null || stat -f '%Lp' "$hf")" = 600 ]
  mcp_call "$hf" "SELECT 1" >/dev/null
  rm -f "$hf"
  ! grep -qE 'pw-S3cr3t|SESSION-TOK|PAT-TOK-XYZ' "$CALLS"
  # the secrets did arrive, through header files and bodies
  grep -q 'X-API-Key: SESSION-TOK' "$CALLS.hdr"
  grep -q 'Authorization: Bearer PAT-TOK-XYZ' "$CALLS.hdr"
  grep -q 'pw-S3cr3t&x' "$CALLS.body"
  grep -q '"database":"demo_tpch"' "$CALLS.body"
  # every curl call takes its body from stdin and its headers from files
  ! grep -E '(^| )(-d|--data|-H [^@])' "$CALLS" | grep -vE -- '-H Content-Type|-H Accept'
  # no header file survives
  [ -z "$(ls "$TMP"/qod-smoke-hdr.* 2>/dev/null)" ]
}

@test "C4 passes, revokes the PAT, and leaves no secret on argv or header file behind" {
  export TMPDIR="$TMP"
  run c4_mcp
  [ "$status" -eq 0 ]
  grep -q 'pat/revoke' "$CALLS"
  grep -q 'PAT-ID-7' "$CALLS.body"
  ! grep -qE 'pw-S3cr3t|SESSION-TOK|PAT-TOK-XYZ' "$CALLS"
  [ -z "$(ls "$TMP"/qod-smoke-hdr.* 2>/dev/null)" ]
}

@test "C4 fails when the row policy is not applied, and still revokes" {
  export TMPDIR="$TMP" ROWS='[[1],[6],[7]]'
  run c4_mcp
  [ "$status" -ne 0 ]
  [[ "$output" == *"expected 6,7"* ]]
  grep -q 'pat/revoke' "$CALLS"
}

@test "C4 fails when the write is not denied, and still revokes" {
  export TMPDIR="$TMP" DELETE_OK=1
  run c4_mcp
  [ "$status" -ne 0 ]
  [[ "$output" == *"not reported as an error"* ]]
  grep -q 'pat/revoke' "$CALLS"
}

@test "C4 fails loudly when the PAT cannot be revoked" {
  export TMPDIR="$TMP" REVOKE_FAIL=1
  run c4_mcp
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not revoke smoke PAT PAT-ID-7"* ]]
}

@test "C4 fails when login yields no token" {
  export TMPDIR="$TMP"
  printf '#!/usr/bin/env bash\ncat >/dev/null; echo "{\\"error\\":\\"x\\"}"\n' >"$TMP/bin/curl"
  run c4_mcp
  [ "$status" -ne 0 ]
  [[ "$output" == *"login as alice failed"* ]]
}

@test "group_clients returns 0 whatever is selected" {
  ONLY=Z
  group_clients
  ONLY=""
  FAILS=0
  c1_adbc() { return 1; }; c2_jdbc() { return 0; }; c3_duckdb_attach() { return 0; }; c4_mcp() { return 0; }
  out="$(group_clients)"
  [[ "$out" == *"FAIL C1"* ]]; [[ "$out" == *"PASS C4"* ]]
}

@test "no smoke EXIT trap reads a variable declared local (bash 3.2 unsets it first)" {
  run python3 "$BM/test/trap_locals.py" "$BM"/smoke/*.sh
  [ "$status" -eq 0 ]
}

@test "the trap/local scanner catches the bash 3.2 bug it guards against" {
  cat >"$TMP/bad.sh" <<'EOS'
f() (
  local pat_hf=""
  cleanup() { rm -f "$pat_hf"; }
  trap 'cleanup' EXIT
  exit 1
)
g() { local x; trap 'echo $x' EXIT; }
EOS
  run python3 "$BM/test/trap_locals.py" "$TMP/bad.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"'pat_hf'"* ]]
  [[ "$output" == *"'x'"* ]]
}

@test "C3 asserts the out-of-policy nation joins zero rows and redacts the password" {
  cat >"$TMP/bin/duckdb" <<'EOS'
#!/usr/bin/env bash
cat >/dev/null
echo "${DUCK_OUT:-JOINED=5,OTHER=0}"
[ -z "${DUCK_FAIL:-}" ] || { echo "boom pw-S3cr3t%26x and pw-S3cr3t&x"; exit 1; }
EOS
  chmod +x "$TMP/bin/duckdb"
  run c3_duckdb_attach
  [ "$status" -eq 0 ]; [[ "$output" == *"PHASE0 Q7"* ]]
  DUCK_OUT="JOINED=5,OTHER=2" run c3_duckdb_attach
  [ "$status" -ne 0 ]; [[ "$output" == *"row policy not applied"* ]]
  DUCK_OUT="JOINED=0,OTHER=0" run c3_duckdb_attach
  [ "$status" -ne 0 ]
  DUCK_FAIL=1 run c3_duckdb_attach
  [ "$status" -ne 0 ]
  [[ "$output" != *"S3cr3t"* ]]
}

@test "PAT is short lived and scoped, and the session is logged out in C4" {
  export TMPDIR="$TMP"
  run c4_mcp
  [ "$status" -eq 0 ]
  grep -q '"tools":\["run_sql"\]' "$CALLS.body"
  grep -q '"databases":\["demo_tpch"\]' "$CALLS.body"
  grep -qE '"expiresAt":"20[0-9]{2}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z"' "$CALLS.body"
  grep -q 'auth/logout' "$CALLS"
}
