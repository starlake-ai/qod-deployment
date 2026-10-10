#!/usr/bin/env bash
# Section 9, "Clients". Runs from the operator workstation (macOS or Linux, bash 3.2).
# Credentials never reach a command line: ADBC/JDBC get them through bash prefix assignments,
# DuckDB through stdin, curl through mode-600 header files and stdin bodies.
# v0.9.11 facts: MCP is POST /mcp, plain JSON, no initialize or session id needed, Bearer PAT only
# (McpRoutes.scala:26-37,72-90,92-176); run_sql takes sql + database (both required), optional
# pool (McpDataTools.scala:207-215); a denial is a normal result with isError true whose text is
# the router reason (McpRoutes.scala:147-148, McpDataTools.scala:86-90).
# Pinned ADBC deps (both exist on PyPI, checked 2026-10-10).
ADBC_VERSION="1.12.0"
PYARROW_VERSION="26.0.0"
JDBC_DRIVER_VERSION="18.1.0"
# SHA-256 of the 18.1.0 jar, checked against Maven Central's published .sha1 on 2026-10-10.
JDBC_DRIVER_SHA256="55e19f0a1feb2ded92c53a8e53b04a9247269852fa140da061b2832a3ac306a3"
JDBC_JAR="${XDG_CACHE_HOME:-$HOME/.cache}/qod-smoke/flight-sql-jdbc-driver-$JDBC_DRIVER_VERSION.jar"
JDBC_JAR_URL="https://repo1.maven.org/maven2/org/apache/arrow/flight-sql-jdbc-driver/$JDBC_DRIVER_VERSION/flight-sql-jdbc-driver-$JDBC_DRIVER_VERSION.jar"

# c_need TOOL...: a missing tool is a failure with a reason, never a pass.
c_need() {
  local t
  for t in "$@"; do command -v "$t" >/dev/null 2>&1 || { echo "needs '$t' on this workstation"; return 1; }; done
}

c_analyst_pw() {
  [ -n "${R_QOD_DEMO_ANALYST_PASSWORD:-}" ] || { echo "QOD_DEMO_ANALYST_PASSWORD missing from qod.env (was provision-demo.sh run?)"; return 1; }
}

# urlenc STR: percent-encode every byte outside the unreserved set (the Quack token is a query string).
urlenc() {
  local s="$1" out="" c i
  local LC_ALL=C
  for (( i = 0; i < ${#s}; i++ )); do
    c="${s:i:1}"
    case "$c" in
      [a-zA-Z0-9.~_-]) out="$out$c" ;;
      *) out="$out$(printf '%%%02X' $(( $(printf '%d' "'$c") & 255 )))" ;;
    esac
  done
  printf '%s' "$out"
}

# sql_quote STR: a SQL string literal body (single quotes doubled).
sql_quote() { printf '%s' "${1//\'/\'\'}"; }

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

c1_adbc() {
  local n
  c_need uv || return 1
  c_analyst_pw || return 1
  n="$(URI="grpc+tls://$QOD_SMOKE_DOMAIN:31338" USER=alice PASSWORD="$R_QOD_DEMO_ANALYST_PASSWORD" \
        TENANT="$DEMO_TENANT" POOL="$DEMO_POOL" \
        uv run --quiet --no-project --with "adbc-driver-flightsql==$ADBC_VERSION" --with "pyarrow==$PYARROW_VERSION" python3 "$HERE/smoke/adbc_probe.py" 2>&1)" \
    || { echo "ADBC probe failed: $(tail -3 <<<"$n")"; return 1; }
  [ "$(grep -E '^[0-9]+$' <<<"$n" | tail -1)" = 25 ] || { echo "ADBC returned '$n', expected 25"; return 1; }
}

# jdbc_fetch_jar: cached, SHA-256 verified, atomically installed.
jdbc_fetch_jar() {
  local tmp
  if [ -f "$JDBC_JAR" ] && [ "$(sha256_of "$JDBC_JAR")" = "$JDBC_DRIVER_SHA256" ]; then return 0; fi
  mkdir -p "$(dirname "$JDBC_JAR")"
  tmp="$JDBC_JAR.part.$$"
  curl -fsSL --max-time 120 -o "$tmp" "$JDBC_JAR_URL" || { rm -f "$tmp"; echo "cannot download $JDBC_JAR_URL"; return 1; }
  if [ "$(sha256_of "$tmp")" != "$JDBC_DRIVER_SHA256" ]; then
    rm -f "$tmp"; echo "flight-sql-jdbc-driver $JDBC_DRIVER_VERSION checksum mismatch"; return 1
  fi
  mv "$tmp" "$JDBC_JAR"
}

# java_major: the major version of the java on PATH (8 for 1.8), empty when unreadable.
java_major() {
  local v
  v="$(java -version 2>&1 | sed -n '1s/.*version "\([0-9][0-9]*\)\(\.\([0-9][0-9]*\)\)\{0,1\}.*/\1 \3/p')"
  set -- $v
  if [ "${1:-}" = 1 ]; then echo "${2:-}"; else echo "${1:-}"; fi
}

c2_jdbc() {
  local n major
  c_need java curl || return 1
  c_analyst_pw || return 1
  major="$(java_major)"
  [[ "$major" =~ ^[0-9]+$ ]] && [ "$major" -ge 17 ] || { echo "needs Java 17+, found '${major:-unknown}'"; return 1; }
  jdbc_fetch_jar || return 1
  n="$(JDBC_URL="jdbc:arrow-flight-sql://$QOD_SMOKE_DOMAIN:31338/?useEncryption=true&tenant=$DEMO_TENANT&pool=$DEMO_POOL" \
        USER=alice PASSWORD="$R_QOD_DEMO_ANALYST_PASSWORD" \
        java --add-opens=java.base/java.nio=ALL-UNNAMED -cp "$JDBC_JAR" "$HERE/smoke/JdbcProbe.java" 2>&1)" \
    || { echo "JDBC probe failed: $(grep -v '^WARNING' <<<"$n" | tail -3)"; return 1; }
  [ "$(grep -E '^[0-9]+$' <<<"$n" | tail -1)" = 25 ] || { echo "JDBC returned '$n', expected 25"; return 1; }
}

# duckdb_attach_sql: the C3 script on stdout. The token is the FlightSQL JDBC query string,
# percent-encoded (duckdb.md "The token"), inside a SQL literal.
duckdb_attach_sql() { # duckdb_attach_sql DOMAIN TENANT POOL USER PASSWORD SCHEMA
  local tok
  tok="tenant=$(urlenc "$2")&pool=$(urlenc "$3")&user=$(urlenc "$4")&password=$(urlenc "$5")"
  printf '%s\n' \
    "INSTALL quack;" \
    "LOAD quack;" \
    "ATTACH 'quack:$(sql_quote "$1"):9494' AS qod (TYPE quack, TOKEN '$(sql_quote "$tok")');" \
    "CREATE TEMP TABLE local_nations AS SELECT * FROM (VALUES (6, 'home'), (7, 'neighbour'), (1, 'other')) t(nationkey, tag);" \
    "SELECT 'JOINED=' || count(*) FILTER (WHERE l.nationkey IN (6, 7)), 'OTHER=' || count(*) FILTER (WHERE l.nationkey = 1) FROM qod.$6.customer c JOIN local_nations l ON c.c_nationkey = l.nationkey;"
}

c3_duckdb_attach() {
  local out n o pw="$R_QOD_DEMO_ANALYST_PASSWORD" enc
  c_need duckdb || return 1
  c_analyst_pw || return 1
  enc="$(urlenc "$pw")"
  # SQL (with the token) goes through stdin, never argv. -bail stops at the first error.
  # Anything echoed from duckdb's output is redacted first (raw and url-encoded password).
  out="$(duckdb -bail -csv -noheader -init /dev/null :memory: 2>&1 \
          < <(duckdb_attach_sql "$QOD_SMOKE_DOMAIN" "$DEMO_TENANT" "$DEMO_POOL" alice "$pw" "$DEMO_SCHEMA"))" \
    || { out="${out//"$enc"/***}"; out="${out//"$pw"/***}"; echo "duckdb failed: $(tail -3 <<<"$out")"; return 1; }
  out="${out//"$enc"/***}"; out="${out//"$pw"/***}"
  # csv row: JOINED=<n>,OTHER=<m>
  o="$(grep -E '^JOINED=[0-9]+,OTHER=[0-9]+$' <<<"$out" | tail -1)"
  n="${o#JOINED=}"; n="${n%%,*}"; o="${o##*OTHER=}"
  [ -n "$n" ] && [ "$n" -gt 0 ] || { echo "attach/join returned no rows for nations 6 and 7: $(tail -3 <<<"$out")"; return 1; }
  [ "$o" = 0 ] || { echo "row policy not applied on the Quack wire: nation 1 matched '$o' rows"; return 1; }
  echo "INFO C3 proves the Quack wire and governance, not DuckDB client certificate verification of $QOD_SMOKE_DOMAIN:9494 (PHASE0 Q7)"
}

# --- MCP and REST helpers: no secret on curl's argv ---------------------------------------------

# hdr_file NAME VALUE: a mode-600 file holding one header line; prints its path.
hdr_file() {
  local f
  f="$(umask 077; mktemp "${TMPDIR:-/tmp}/qod-smoke-hdr.XXXXXX")" || return 1
  printf '%s: %s\n' "$1" "$2" >"$f"
  printf '%s' "$f"
}

# api_post PATH [HEADERFILE]: POST the JSON body on stdin to https://<domain>PATH.
api_post() {
  local -a h=()
  [ -z "${2:-}" ] || h=(-H "@$2")
  curl -fsS --max-time 60 -X POST "https://$QOD_SMOKE_DOMAIN$1" ${h[@]+"${h[@]}"} \
    -H 'Content-Type: application/json' --data-binary @-
}

# login_session USER PASSWORD TENANT: prints the session token. The password reaches jq through
# its environment, and curl through stdin.
login_session() {
  local resp
  resp="$(PW="$2" jq -cn --arg u "$1" --arg t "$3" '{username:$u,password:env.PW,tenant:$t}' \
          | api_post /api/auth/login)" || return 1
  jq -er '.token' <<<"$resp"
}

# iso_in_minutes N: ISO-8601 UTC instant N minutes from now (BSD date on macOS, GNU date on Linux).
iso_in_minutes() {
  date -u -v+"$1"M +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "+$1 minutes" +%Y-%m-%dT%H:%M:%SZ
}

# pat_create SESSIONTOKEN NAME: prints "<id> <token>". Short lived, run_sql only, demo database only.
pat_create() {
  local hf resp rc=0
  hf="$(hdr_file X-API-Key "$1")" || return 1
  resp="$(jq -cn --arg n "$2" --arg e "$(iso_in_minutes 15)" --arg db "$DEMO_DB" \
          '{name:$n,expiresAt:$e,tools:["run_sql"],databases:[$db],dropAdmin:true}' | api_post /api/auth/pat/create "$hf")" || rc=$?
  rm -f "$hf"
  [ "$rc" = 0 ] || return 1
  jq -er '"\(.id) \(.token)"' <<<"$resp"
}

# pat_revoke SESSIONTOKEN ID
pat_revoke() {
  local hf rc=0
  hf="$(hdr_file X-API-Key "$1")" || return 1
  jq -cn --arg i "$2" '{id:$i}' | api_post /api/auth/pat/revoke "$hf" >/dev/null || rc=$?
  rm -f "$hf"
  return "$rc"
}

# session_logout SESSIONTOKEN: POST /api/auth/logout (AuthEndpoints.scala:89-100, X-API-Key).
session_logout() {
  local hf rc=0
  hf="$(hdr_file X-API-Key "$1")" || return 1
  printf '{}' | api_post /api/auth/logout "$hf" >/dev/null || rc=$?
  rm -f "$hf"
  return "$rc"
}

# mcp_call PATFILE SQL: one run_sql tools/call; PATFILE is a header file holding the Bearer line.
# v0.9.11 needs no initialize and no session id (McpRoutes.scala:26-27).
mcp_call() {
  jq -cn --arg sql "$2" --arg db "$DEMO_DB" --arg p "$DEMO_POOL" \
    '{jsonrpc:"2.0",id:1,method:"tools/call",params:{name:"run_sql",arguments:{sql:$sql,database:$db,pool:$p}}}' \
    | curl -fsS --max-time 120 "https://$QOD_SMOKE_DOMAIN/mcp" -H "@$1" \
        -H 'Content-Type: application/json' -H 'Accept: application/json' --data-binary @-
}

# mcp_is_error: stdin is the JSON-RPC reply; exit 0 when it is a tool error, 1 when a clean result,
# 2 when it is not a tool result at all (JSON-RPC error, garbage).
mcp_is_error() {
  local b
  b="$(jq -r 'if (.result.isError? == true) then "yes" elif (.result.isError? == false) then "no" else "other" end' 2>/dev/null)" || return 2
  case "$b" in yes) return 0 ;; no) return 1 ;; *) return 2 ;; esac
}

# mcp_error_text: the text of a tool error.
mcp_error_text() { jq -r '.result.content[0].text // empty' 2>/dev/null; }

# mcp_first_column: stdin is the JSON-RPC reply of a successful run_sql; prints the first column
# of every row, comma joined (the result text is itself a JSON document, McpDataTools.scala:126-132).
mcp_first_column() {
  jq -er '.result.content[0].text | fromjson | [.rows[][0] | tostring] | join(",")' 2>/dev/null
}

c4_mcp() (
  # No `local` for anything the EXIT trap reads: bash 3.2 unwinds locals before the trap runs on
  # an explicit `exit`. The ( ) body is already a subshell, so these do not leak.
  session="" id="" pat_hf=""
  local pat out rc nations line
  c_need curl jq || exit 1
  c_analyst_pw || exit 1
  cleanup() {
    local r=0
    if [ -n "$id" ] && [ -n "$session" ]; then
      pat_revoke "$session" "$id" || r=$?
      if [ "$r" != 0 ]; then echo "WARNING: could not revoke smoke PAT $id, revoke it by hand"; fi
    fi
    [ -z "$pat_hf" ] || rm -f "$pat_hf"
    if [ -n "$session" ]; then session_logout "$session" || echo "WARNING: could not log out the smoke session"; fi
    return "$r"
  }
  trap 'cleanup || exit 1' EXIT
  session="$(login_session alice "$R_QOD_DEMO_ANALYST_PASSWORD" "$DEMO_TENANT")" || { echo "login as alice failed"; exit 1; }
  line="$(pat_create "$session" smoke-mcp)" || { echo "could not mint a PAT"; exit 1; }
  id="${line%% *}"; pat="${line#* }"
  [ -n "$id" ] && [ -n "$pat" ] && [ "$id" != null ] && [ "$pat" != null ] || { echo "PAT response lacked id or token"; exit 1; }
  pat_hf="$(hdr_file Authorization "Bearer $pat")" || exit 1
  # 1. the row policy applies over MCP: analysts see nations 6 and 7 only.
  out="$(mcp_call "$pat_hf" "SELECT DISTINCT c_nationkey FROM $DEMO_SCHEMA.customer ORDER BY 1")" || { echo "MCP read request failed"; exit 1; }
  rc=0; mcp_is_error <<<"$out" || rc=$?
  [ "$rc" = 1 ] || { echo "MCP read did not return a result: $(mcp_error_text <<<"$out" | head -c 300)"; exit 1; }
  nations="$(mcp_first_column <<<"$out")" || { echo "cannot parse MCP rows"; exit 1; }
  [ "$nations" = "6,7" ] || { echo "row policy over MCP: analyst sees nations '$nations', expected 6,7"; exit 1; }
  # 2. a write is denied for the ACL reason (same router as Flight SQL: "access denied: ... lacks grants on").
  out="$(mcp_call "$pat_hf" "DELETE FROM $DEMO_SCHEMA.region WHERE r_regionkey = 99")" || { echo "MCP write request failed"; exit 1; }
  rc=0; mcp_is_error <<<"$out" || rc=$?
  [ "$rc" = 0 ] || { echo "MCP write was not reported as an error (rc $rc)"; exit 1; }
  mcp_error_text <<<"$out" | grep -q 'access denied: .*lacks grants on' \
    || { echo "MCP write failed for another reason: $(mcp_error_text <<<"$out" | head -c 300)"; exit 1; }
)

group_clients() {
  selected C1 && check C1 "ADBC Python over grpc+tls" c1_adbc
  selected C2 && check C2 "JDBC Flight SQL with the documented URL" c2_jdbc
  selected C3 && check C3 "DuckDB CLI ATTACH quack: joins local and governed remote" c3_duckdb_attach
  selected C4 && check C4 "MCP through Caddy with a PAT, RBAC on run_sql" c4_mcp
  return 0
}
