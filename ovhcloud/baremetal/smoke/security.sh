#!/usr/bin/env bash
# Section 9, "Security". Runs from the operator workstation (macOS or Linux, bash 3.2).

X1_OPEN=(443 31338 9494)
X1_CLOSED=(80 20900 21900 21901 22500 9090 3000 2019 5432)

# have_cmd TOOL...: fail loudly when a tool this check needs is missing.
have_cmd() {
  local t
  for t in "$@"; do command -v "$t" >/dev/null 2>&1 || { echo "needs '$t' on this workstation"; return 1; }; done
}

# domain_has_aaaa: true when the domain publishes an AAAA record (dual-stack firewall).
domain_has_aaaa() {
  local out
  if command -v dig >/dev/null 2>&1; then
    out="$(dig +short +time=5 +tries=2 AAAA "$QOD_SMOKE_DOMAIN" 2>/dev/null)" || return 1
    grep -q ':' <<<"$out"
  else
    out="$(nslookup -type=AAAA "$QOD_SMOKE_DOMAIN" 2>/dev/null)" || return 1
    grep -E '^Address(es)?:' <<<"$out" | grep -v '#' | grep -q ':'
  fi
}

# x1_family 4|6: ports that must answer, ports that must not, over one IP family.
x1_family() {
  local fam="$1" p bad=0
  for p in "${X1_OPEN[@]}"; do
    nc "-$fam" -z -w 5 "$QOD_SMOKE_DOMAIN" "$p" 2>/dev/null || {
      if [ "$fam" = 6 ] && [ "$p" != 443 ]; then
        echo "INFO IPv6 port $p does not answer from here (is this workstation in CLIENT_CIDRS over IPv6?)"
      else
        echo "IPv$fam port $p closed, expected open"; bad=1
      fi
    }
  done
  for p in "${X1_CLOSED[@]}"; do
    if nc "-$fam" -z -w 3 "$QOD_SMOKE_DOMAIN" "$p" 2>/dev/null; then echo "IPv$fam port $p open, expected closed"; bad=1; fi
  done
  # 22 is open to ADMIN_CIDRS by design; from this admin workstation it is information, not a failure.
  if nc "-$fam" -z -w 3 "$QOD_SMOKE_DOMAIN" 22 2>/dev/null; then
    echo "INFO IPv$fam port 22 answers (expected from an admin CIDR; its closure to others is a manual check)"
  fi
  return "$bad"
}

x1_ports() {
  local bad=0 out
  have_cmd nc || return 1
  out="$(x1_family 4)" || bad=1
  [ -z "$out" ] || echo "$out"
  if domain_has_aaaa; then
    if nc -6 -z -w 5 "$QOD_SMOKE_DOMAIN" 443 2>/dev/null; then
      out="$(x1_family 6)" || bad=1
      [ -z "$out" ] || echo "$out"
    elif [ "${QOD_SMOKE_NO_IPV6:-0}" = 1 ]; then
      echo "INFO IPv6 not checked: $QOD_SMOKE_DOMAIN has an AAAA record but QOD_SMOKE_NO_IPV6=1 (no IPv6 on this workstation)"
    else
      echo "$QOD_SMOKE_DOMAIN has an AAAA record but 443 does not answer over IPv6 from here; fix IPv6 or set QOD_SMOKE_NO_IPV6=1 if this workstation has none"
      bad=1
    fi
  else
    echo "INFO no AAAA record for $QOD_SMOKE_DOMAIN, IPv6 not checked"
  fi
  return "$bad"
}

x2_metrics() {
  local code path
  have_cmd curl nc || return 1
  for path in /metrics /metrics/ /metrics/anything; do
    code="$(curl -s -o /dev/null --max-time 20 -w '%{http_code}' "https://$QOD_SMOKE_DOMAIN$path")" || code="curl-failed"
    [ "$code" = 404 ] || { echo "$path returned '$code' through Caddy, expected 404"; return 1; }
  done
  if nc -z -w 5 "$QOD_SMOKE_DOMAIN" 20900 2>/dev/null; then echo "20900 (manager REST, serves /metrics) reachable"; return 1; fi
  return 0
}

# find_openssl: print a usable OpenSSL (1.1.1+ or 3.x). macOS ships LibreSSL as /usr/bin/openssl,
# which lacks -verify_hostname, so look for Homebrew's OpenSSL or QOD_SMOKE_OPENSSL.
find_openssl() {
  local c v
  for c in "${QOD_SMOKE_OPENSSL:-}" "$(command -v openssl 2>/dev/null || true)" \
           /opt/homebrew/opt/openssl@3/bin/openssl /usr/local/opt/openssl@3/bin/openssl; do
    [ -n "$c" ] && [ -x "$c" ] || continue
    v="$("$c" version 2>/dev/null)" || continue
    case "$v" in "OpenSSL 3."*|"OpenSSL 1.1.1"*) echo "$c"; return 0 ;; esac
  done
  echo "X3 needs OpenSSL 1.1.1 or 3.x (LibreSSL cannot verify the hostname): brew install openssl@3, or set QOD_SMOKE_OPENSSL" >&2
  return 1
}

x3_certs() {
  local ossl p out bad=0
  have_cmd nc || return 1
  ossl="$(find_openssl)" || return 1
  for p in 443 31338 9494; do
    local alpn=()
    [ "$p" = 31338 ] && alpn=(-alpn h2)   # the gRPC edge expects HTTP/2 ALPN
    nc -z -w 5 "$QOD_SMOKE_DOMAIN" "$p" 2>/dev/null || { echo "port $p: not reachable"; bad=1; continue; }
    out="$("$ossl" s_client -connect "$QOD_SMOKE_DOMAIN:$p" -servername "$QOD_SMOKE_DOMAIN" ${alpn[@]+"${alpn[@]}"} \
      -verify_return_error -verify_hostname "$QOD_SMOKE_DOMAIN" </dev/null 2>&1)" || true
    if ! grep -q "Verify return code: 0 (ok)" <<<"$out"; then
      echo "port $p: certificate does not verify for $QOD_SMOKE_DOMAIN: $(grep -E 'verify error|Verify return code|errno|alert' <<<"$out" | head -2 | tr '\n' ' ')"
      bad=1; continue
    fi
    # Not about to expire: Caddy renews at 30 days, so under 7 days left means renewal is broken.
    if ! "$ossl" s_client -connect "$QOD_SMOKE_DOMAIN:$p" -servername "$QOD_SMOKE_DOMAIN" ${alpn[@]+"${alpn[@]}"} </dev/null 2>/dev/null \
         | "$ossl" x509 -noout -checkend 604800 >/dev/null 2>&1; then
      echo "port $p: certificate expires within 7 days (or could not be read)"; bad=1
    fi
  done
  return "$bad"
}

x4_pg_private() {
  local out
  have_cmd nc || return 1
  [ -n "${R_QOD_PG_HOST:-}" ] && [ -n "${R_QOD_PG_PORT:-}" ] || { echo "QOD_PG_HOST or QOD_PG_PORT missing from qod.env"; return 1; }
  if nc -z -w 5 "$R_QOD_PG_HOST" "$R_QOD_PG_PORT" 2>/dev/null; then
    echo "managed PG $R_QOD_PG_HOST:$R_QOD_PG_PORT answers from the internet"; return 1
  fi
  out="$(host "sudo /opt/qod-deploy/preflight.sh 2>&1")" || true
  grep -q '^PASS pg_tls$' <<<"$out" || { echo "preflight pg_tls did not pass from the host"; return 1; }
  grep -q '^PASS pg_cleartext_refused$' <<<"$out" || { echo "preflight pg_cleartext_refused did not pass: cleartext may be accepted"; return 1; }
}

# csv_lines OUT: CSV output without CR and quotes, empty lines dropped.
csv_lines() { tr -d '\r"' <<<"$1" | grep -v '^$' || true; }

x5_rbac() {
  local out rc cnt data n bad nations
  # 1. analyst write is denied, for the ACL reason. v0.9.11 text, from
  #    FlightSqlRouter.scala:531 + PostgresAclValidator.scala:148-151:
  #    "access denied: user:alice lacks grants on <catalog.schema.table>:<verb>"
  out="$(sql_as alice R_QOD_DEMO_ANALYST_PASSWORD "INSERT INTO $DEMO_SCHEMA.region VALUES (99, 'X', 'x')" 2>&1)"; rc=$?
  [ "$rc" != 0 ] || { echo "analyst INSERT succeeded"; return 1; }
  grep -qE 'access denied: .*lacks grants on' <<<"$out" || { echo "INSERT failed for another reason: $out"; return 1; }
  cnt="$(sql_admin "SELECT count(*) FROM $DEMO_SCHEMA.region WHERE r_regionkey = 99" --csv 2>&1)" \
    || { echo "cannot verify the denied row is absent: $cnt"; return 1; }
  [ "$(csv_lines "$cnt" | tail -1)" = 0 ] || { echo "the denied INSERT left a row behind: $cnt"; return 1; }
  # 2. row policy: analysts only see nations 6 and 7.
  out="$(sql_as alice R_QOD_DEMO_ANALYST_PASSWORD "SELECT DISTINCT c_nationkey FROM $DEMO_SCHEMA.customer ORDER BY 1" --csv 2>&1)" \
    || { echo "analyst row-policy query failed: $out"; return 1; }
  nations="$(csv_lines "$out" | grep -E '^[0-9]+$' | paste -sd, -)"
  [ "$nations" = "6,7" ] || { echo "row policy: analyst sees nations '$nations', expected 6,7"; return 1; }
  # 3. column mask: every phone is masked.
  out="$(sql_as alice R_QOD_DEMO_ANALYST_PASSWORD "SELECT c_phone FROM $DEMO_SCHEMA.customer LIMIT 5" --csv 2>&1)" \
    || { echo "analyst phone query failed: $out"; return 1; }
  data="$(csv_lines "$out" | grep -v '^c_phone$' || true)"
  n="$(grep -c . <<<"$data" || true)"
  bad="$(grep -vc '^\*\*\*-\*\*\*-[0-9]\{4\}$' <<<"$data" || true)"
  { [ "${n:-0}" -ge 1 ] && [ "${bad:-1}" = 0 ]; } || { echo "phone not masked for analyst: $data"; return 1; }
  # 4. control: the engineer role has no policy, so the mask and the row filter are role specific.
  out="$(sql_as bob R_QOD_DEMO_ENGINEER_PASSWORD "SELECT count(DISTINCT c_nationkey) FROM $DEMO_SCHEMA.customer" --csv 2>&1)" \
    || { echo "engineer query failed: $out"; return 1; }
  [ "$(csv_lines "$out" | tail -1)" = 25 ] || { echo "engineer should see all 25 nations: $out"; return 1; }
  out="$(sql_as bob R_QOD_DEMO_ENGINEER_PASSWORD "SELECT c_phone FROM $DEMO_SCHEMA.customer LIMIT 3" --csv 2>&1)" \
    || { echo "engineer phone query failed: $out"; return 1; }
  if csv_lines "$out" | grep -q '^\*\*\*'; then echo "engineer sees masked phones: $out"; return 1; fi
}

# v0.9.11: with QOD_REQUIRE_ENCRYPTION=true a create without --encrypted is refused with
# 400 "this deployment requires encryption at rest (QOD_REQUIRE_ENCRYPTION): pass encrypted=true"
# (TenantDbHandlers.scala:80-81); the CLI prints it as "error: 400 invalid: <message>" and exits 1.
x6_encryption_required() {
  local out rc list full="${DEMO_TENANT}_plaincheck"
  out="$(mgmt database create --tenant "$DEMO_TENANT" --name plaincheck --kind ducklake --managed-storage 2>&1)"; rc=$?
  if [ "$rc" = 0 ]; then
    mgmt database delete --tenant "$DEMO_TENANT" --name "$full" --purge-managed-data >/dev/null 2>&1 || echo "WARNING: could not delete $full, remove it by hand"
    echo "unencrypted database was accepted"; return 1
  fi
  grep -q 'requires encryption at rest (QOD_REQUIRE_ENCRYPTION)' <<<"$out" || { echo "refused for another reason: $out"; return 1; }
  list="$(mgmt --json database list --tenant "$DEMO_TENANT" 2>/dev/null)" || { echo "cannot list databases to confirm none was created"; return 1; }
  if jq -e --arg n "$full" '[.. | objects | select(.name? == $n)] | length > 0' <<<"$list" >/dev/null; then
    echo "the refused create left database $full behind"; return 1
  fi
}

# x7_repo_scan: no secret from qod.env occurs in the repo (tracked and untracked files).
# The values reach git grep through a mode-600 file (-f), never argv.
x7_repo_scan() {
  ( umask 077
    local pat top n v rc short=0 count=0
    pat="$(mktemp)" || exit 1
    trap 'rm -f "$pat"' EXIT
    for n in $(compgen -v R_ | grep -E '^R_[A-Z0-9_]*(PASSWORD|SECRET|API_KEY)'); do
      v="${!n}"
      [ -n "$v" ] || continue
      if [ "${#v}" -lt 8 ]; then short=$((short + 1)); continue; fi
      printf '%s\n' "$v" >>"$pat"; count=$((count + 1))
    done
    [ "$short" = 0 ] || echo "INFO $short short secret value(s) not scanned in the repo"
    [ "$count" -gt 0 ] || { echo "no secret values fetched from qod.env, repo scan would be vacuous"; exit 1; }
    top="$(git -C "$HERE" rev-parse --show-toplevel)" || { echo "not inside a git work tree"; exit 1; }
    git -C "$top" grep -I -l -F -f "$pat" --untracked >/dev/null 2>&1; rc=$?
    case "$rc" in
      0) echo "LEAK repo"; exit 1 ;;
      1) exit 0 ;;
      *) echo "git grep failed (exit $rc)"; exit 1 ;;
    esac )
}

x7_secrets() {
  local out rc body
  out="$(host "sudo bash -s" <"$HERE/smoke/host-secret-scan.sh" 2>&1)"; rc=$?
  body="$(grep -v '^INFO ' <<<"$out" || true)"
  grep '^INFO ' <<<"$out" || true
  [ "$body" = CLEAN ] || { echo "host scan (exit $rc): $body"; return 1; }
  out="$(x7_repo_scan)" || { echo "$out"; return 1; }
  [ -z "$out" ] || echo "$out"
  return 0
}

group_security() {
  if selected X1; then check X1 "only 443, 31338, 9494 (and 22 from admin IPs) answer, IPv4 and IPv6" x1_ports; fi
  if selected X2; then check X2 "/metrics not reachable from the internet" x2_metrics; fi
  if selected X3; then check X3 "Flight SQL, Quack and UI present a valid public certificate" x3_certs; fi
  if selected X4; then check X4 "managed PG: not internet reachable, TLS only" x4_pg_private; fi
  if selected X5; then check X5 "analyst denied writes, masked column, row policy" x5_rbac; fi
  if selected X6; then check X6 "unencrypted database creation refused" x6_encryption_required; fi
  if selected X7; then check X7 "no secret in ps, journald, initSql or repo" x7_secrets; fi
}
