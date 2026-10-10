#!/usr/bin/env bash
# Section 9, "Security". Runs from the operator workstation (macOS or Linux, bash 3.2).

X1_OPEN=(443 31338 9494)
X1_CLOSED=(80 20900 21900 21901 22500 9090 3000 2019 5432)

# have_cmd TOOL...: fail loudly when a tool this check needs is missing.
have_cmd() {
  local t
  for t in "$@"; do command -v "$t" >/dev/null 2>&1 || { echo "needs '$t' on this workstation"; return 1; }; done
}

# domain_has_aaaa: exit 0 when the domain publishes an AAAA record, 1 when it has none, 2 when
# the resolver failed (SERVFAIL, timeout, no tool): a resolver failure is never "no AAAA".
domain_has_aaaa() {
  local out rc=0
  if command -v dig >/dev/null 2>&1; then
    out="$(dig +time=5 +tries=2 AAAA "$QOD_SMOKE_DOMAIN" 2>&1)" || rc=$?
    [ "$rc" = 0 ] || return 2
    grep -q 'status: NOERROR' <<<"$out" || return 2
    grep -E '^[^;].*[[:space:]]AAAA[[:space:]]' <<<"$out" >/dev/null && return 0
    return 1
  elif command -v nslookup >/dev/null 2>&1; then
    out="$(nslookup -type=AAAA "$QOD_SMOKE_DOMAIN" 2>&1)" || rc=$?
    if [ "$rc" != 0 ]; then
      grep -qiE "no answer|has no AAAA" <<<"$out" && return 1
      return 2
    fi
    grep -E '^Address(es)?:' <<<"$out" | grep -v '#' | grep -q ':' && return 0
    return 1
  fi
  return 2
}

# listener_ports: stdin is `ss -Htln` output; prints the distinct ports of every listener that is
# not loopback-only (127.0.0.0/8, ::1, ::ffff:127.*, scoped link-local fe80::...%iface).
listener_ports() {
  local line addr ip port
  while IFS= read -r line; do
    set -- $line
    addr="${4:-}"
    [ -n "$addr" ] || continue
    port="${addr##*:}"; ip="${addr%:*}"; ip="${ip#[}"; ip="${ip%]}"; ip="${ip%%\%*}"
    [[ "$port" =~ ^[0-9]+$ ]] || continue
    case "$ip" in 127.*|::1|::ffff:127.*|fe80:*) continue ;; esac
    echo "$port"
  done | sort -un
}

# x1_family 4|6: ports that must answer, ports that must not, over one IP family.
# The "must not" set is the static list plus every port the host reports listening (X1_LISTEN).
x1_family() {
  local fam="$1" p bad=0 seen=" "
  for p in "${X1_OPEN[@]}"; do
    nc "-$fam" -z -w 5 "$QOD_SMOKE_DOMAIN" "$p" 2>/dev/null || {
      if [ "$fam" = 6 ] && [ "$p" != 443 ]; then
        echo "INFO IPv6 port $p does not answer from here (is this workstation in CLIENT_CIDRS over IPv6?)"
      else
        echo "IPv$fam port $p closed, expected open"; bad=1
      fi
    }
  done
  # shellcheck disable=SC2086 # X1_LISTEN is a space separated port list
  for p in "${X1_CLOSED[@]}" ${X1_LISTEN:-}; do
    case "$seen" in *" $p "*) continue ;; esac
    seen="$seen$p "
    case "$p" in 22|443|31338|9494) continue ;; esac
    if nc "-$fam" -z -w 3 "$QOD_SMOKE_DOMAIN" "$p" 2>/dev/null; then echo "IPv$fam port $p open, expected closed"; bad=1; fi
  done
  # 22 is open to ADMIN_CIDRS by design; from this admin workstation it is information, not a failure.
  if nc "-$fam" -z -w 3 "$QOD_SMOKE_DOMAIN" 22 2>/dev/null; then
    echo "INFO IPv$fam port 22 answers (expected from an admin CIDR; its closure to others is a manual check)"
  fi
  return "$bad"
}

x1_ports() {
  local bad=0 out ss rc=0
  have_cmd nc || return 1
  ss="$(host "ss -Htln" 2>&1)" || { echo "cannot list listeners on the host: $ss"; return 1; }
  [ -n "$ss" ] || { echo "host reports no listening TCP sockets, which cannot be right"; return 1; }
  X1_LISTEN="$(listener_ports <<<"$ss" | tr '\n' ' ')"
  echo "INFO host non-loopback listeners: ${X1_LISTEN:-none}"
  out="$(x1_family 4)" || bad=1
  [ -z "$out" ] || echo "$out"
  domain_has_aaaa || rc=$?
  if [ "$rc" = 0 ]; then
    if nc -6 -z -w 5 "$QOD_SMOKE_DOMAIN" 443 2>/dev/null; then
      out="$(x1_family 6)" || bad=1
      [ -z "$out" ] || echo "$out"
    elif [ "${QOD_SMOKE_NO_IPV6:-0}" = 1 ]; then
      echo "INFO IPv6 not checked: $QOD_SMOKE_DOMAIN has an AAAA record but QOD_SMOKE_NO_IPV6=1 (no IPv6 on this workstation)"
    else
      echo "$QOD_SMOKE_DOMAIN has an AAAA record but 443 does not answer over IPv6 from here; fix IPv6 or set QOD_SMOKE_NO_IPV6=1 if this workstation has none"
      bad=1
    fi
  elif [ "$rc" = 1 ]; then
    echo "INFO no AAAA record for $QOD_SMOKE_DOMAIN, IPv6 not checked"
  else
    echo "AAAA lookup for $QOD_SMOKE_DOMAIN failed (resolver error or no dig/nslookup): IPv6 exposure cannot be ruled out"
    bad=1
  fi
  return "$bad"
}

# X2: /metrics is unauthenticated (MetricsEndpoint.scala:8-25) and must never be public. Caddy
# answers 404 on /metrics and /metrics/*; its path matcher is case-insensitive and works on the
# decoded, slash-merged path (checked against caddy 2.6.2, the Ubuntu 24.04 package). The variants
# below must not leak: none may return Prometheus "# TYPE" or "# HELP" lines, whatever the status.
X2_VARIANTS=(//metrics /METRICS /Metrics /%6Detrics /metrics/ '/metrics?x=1' '/metrics;x')
x2_metrics() {
  local code path out n seen=""
  have_cmd curl nc || return 1
  # Positive control: the marker really is in the manager's /metrics on the host's loopback,
  # so its absence through Caddy means something.
  n="$(host "curl -fsS --max-time 10 http://127.0.0.1:20900/metrics | grep -c '^# TYPE '" 2>/dev/null | tr -d '[:space:]' || true)"
  [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -gt 0 ] \
    || { echo "cannot confirm '# TYPE' lines on the host's loopback /metrics (got '$n'): the content check would prove nothing"; return 1; }
  for path in /metrics /metrics/ /metrics/anything; do
    code="$(curl -s --path-as-is -o /dev/null --max-time 20 -w '%{http_code}' "https://$QOD_SMOKE_DOMAIN$path")" || code="curl-failed"
    [ "$code" = 404 ] || { echo "$path returned '$code' through Caddy, expected 404"; return 1; }
  done
  for path in "${X2_VARIANTS[@]}"; do
    out="$(curl -s --path-as-is --max-time 20 -w '\n%{http_code}' "https://$QOD_SMOKE_DOMAIN$path")" \
      || { echo "$path could not be fetched through Caddy: a leak cannot be ruled out"; return 1; }
    code="$(tail -n 1 <<<"$out")"
    if sed '$d' <<<"$out" | grep -qE '^# (TYPE|HELP) '; then
      echo "$path served metrics content (HTTP $code) through Caddy"; return 1
    fi
    seen="$seen $path=$code"
  done
  echo "INFO no metrics content through Caddy:$seen"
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

# X4a: the host reaches managed PG over TLS only (preflight, run on the host).
x4a_pg_tls() {
  local out
  out="$(host "sudo /opt/qod-deploy/preflight.sh 2>&1")" || true
  grep -q '^PASS pg_tls$' <<<"$out" || { echo "preflight pg_tls did not pass from the host"; return 1; }
  grep -q '^PASS pg_cleartext_refused$' <<<"$out" || { echo "preflight pg_cleartext_refused did not pass: cleartext may be accepted"; return 1; }
}

# addr_class ADDR: private (RFC1918, CGNAT 100.64/10, loopback, link-local, fc00::/7, fe80::/10) or public.
addr_class() {
  local a
  a="$(tr 'A-F' 'a-f' <<<"$1")"
  case "$a" in
    10.*|127.*|192.168.*|169.254.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*) echo private ;;
    100.6[4-9].*|100.[7-9][0-9].*|100.1[01][0-9].*|100.12[0-7].*) echo private ;;
    fc*:*|fd*:*|fe8*:*|fe9*:*|fea*:*|feb*:*|::1) echo private ;;
    *) echo public ;;
  esac
}

# resolve_addrs HOST: IPv4 and IPv6 addresses of HOST, one per line; fails when none resolve.
resolve_addrs() {
  local h="$1" out=""
  if [[ "$h" =~ ^[0-9.]+$ || "$h" == *:* ]]; then echo "$h"; return 0; fi
  if command -v dig >/dev/null 2>&1; then
    out="$( { dig +short +time=5 +tries=2 A "$h"; dig +short +time=5 +tries=2 AAAA "$h"; } 2>/dev/null \
            | grep -E '^[0-9a-fA-F:.]+$' || true)"
  elif command -v python3 >/dev/null 2>&1; then
    out="$(python3 -c 'import socket,sys; print("\n".join(sorted({a[4][0] for a in socket.getaddrinfo(sys.argv[1], None)})))' "$h" 2>/dev/null || true)"
  fi
  [ -n "$out" ] || return 1
  echo "$out"
}

# x4b_probe_public: FAIL when a public address of the managed PG (or QOD_SMOKE_PG_PUBLIC_HOST) answers.
x4b_probe_public() {
  local a addrs pub="${QOD_SMOKE_PG_PUBLIC_HOST:-}" targets="" n=0
  have_cmd nc || return 1
  addrs="$(resolve_addrs "$R_QOD_PG_HOST")" || { echo "$R_QOD_PG_HOST does not resolve from this workstation"; return 1; }
  for a in $addrs; do [ "$(addr_class "$a")" = public ] && targets="$targets $a"; done
  if [ -n "$pub" ]; then
    for a in $(resolve_addrs "$pub") ; do targets="$targets $a"; n=1; done
    [ "$n" = 1 ] || { echo "QOD_SMOKE_PG_PUBLIC_HOST=$pub does not resolve"; return 1; }
  fi
  [ -n "$targets" ] || { echo "no public address to probe"; return 1; }
  for a in $targets; do
    if nc -z -w 5 "$a" "$R_QOD_PG_PORT" 2>/dev/null; then echo "managed PG answers on public address $a:$R_QOD_PG_PORT"; return 1; fi
  done
}

# x4b_mode: prints "skip <why>" when the name only resolves to private addresses and no public
# endpoint was given, "run" when a public address is probeable, "fail <why>" otherwise.
x4b_mode() {
  local addrs a anypub=0
  [ -n "${R_QOD_PG_HOST:-}" ] && [ -n "${R_QOD_PG_PORT:-}" ] || { echo "fail QOD_PG_HOST or QOD_PG_PORT missing from qod.env"; return 0; }
  addrs="$(resolve_addrs "$R_QOD_PG_HOST")" || { echo "fail $R_QOD_PG_HOST does not resolve from this workstation"; return 0; }
  for a in $addrs; do [ "$(addr_class "$a")" = public ] && anypub=1; done
  if [ "$anypub" = 1 ] || [ -n "${QOD_SMOKE_PG_PUBLIC_HOST:-}" ]; then echo run; return 0; fi
  echo "skip $R_QOD_PG_HOST resolves to private addresses only ($(tr '\n' ' ' <<<"$addrs")): a workstation probe proves nothing. Manual: verify in the OVHcloud console that the cluster's authorised IPs equal the vRack subnet only, no public IPs"
}

x4b_fail() { echo "$*"; return 1; }

# csv_lines OUT: CSV output without CR and quotes, empty lines dropped.
csv_lines() { tr -d '\r"' <<<"$1" | grep -v '^$' || true; }

x5_rbac() {
  local out rc cnt data n bad nations
  # 1. analyst write is denied, for the ACL reason. v0.9.11 text, from
  #    FlightSqlRouter.scala:531 + PostgresAclValidator.scala:148-151:
  #    "access denied: user:alice lacks grants on <catalog.schema.table>:<verb>"
  out="$(sql_as alice R_QOD_DEMO_ANALYST_PASSWORD "INSERT INTO $DEMO_SCHEMA.region VALUES (99, 'X', 'x')" 2>&1)"; rc=$?
  if [ "$rc" = 0 ]; then
    sql_admin "DELETE FROM $DEMO_SCHEMA.region WHERE r_regionkey = 99" >/dev/null 2>&1 || echo "WARNING: could not delete region row 99, remove it by hand"
    echo "analyst INSERT succeeded"; return 1
  fi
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

# x7_repo_scan: no secret from qod.env occurs in the repo (tracked and untracked files, and all history).
# The values reach git grep through a mode-600 file (-f), never argv.
x7_repo_scan() {
  ( umask 077
    # `pat` is read by the EXIT trap: no `local` (bash 3.2 unsets locals before the trap runs).
    local top n v rc short=0 count=0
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
      1) ;;
      *) echo "git grep failed (exit $rc)"; exit 1 ;;
    esac
    # History too: a secret committed and later removed is still leaked. No -q on grep, so
    # git log is read to the end and PIPESTATUS stays meaningful.
    git -C "$top" log --all -p --no-color 2>/dev/null | grep -F -f "$pat" >/dev/null
    rc=("${PIPESTATUS[@]}")
    [ "${rc[0]}" = 0 ] || { echo "git log failed (exit ${rc[0]})"; exit 1; }
    case "${rc[1]}" in
      0) echo "LEAK repo history"; exit 1 ;;
      1) exit 0 ;;
      *) echo "grep over history failed (exit ${rc[1]})"; exit 1 ;;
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
  if selected X4a; then check X4a "managed PG over TLS only (cleartext refused)" x4a_pg_tls; fi
  if selected X4b; then
    local mode; mode="$(x4b_mode)"
    case "$mode" in
      run) check X4b "managed PG reachable only from the vRack (no public answer)" x4b_probe_public ;;
      skip*) skip X4b "managed PG reachable only from the vRack" "${mode#skip }" ;;
      *) check X4b "managed PG reachable only from the vRack" x4b_fail "${mode#fail }" ;;
    esac
  fi
  if selected X5; then check X5 "analyst denied writes, masked column, row policy" x5_rbac; fi
  if selected X6; then check X6 "unencrypted database creation refused" x6_encryption_required; fi
  if selected X7; then check X7 "no secret in ps, journald, initSql or repo" x7_secrets; fi
}
