#!/usr/bin/env bash
# Runs a FAILING C4 path under the system /bin/bash (3.2 on macOS) and asserts the smoke PAT was
# revoked and no header file with the PAT survived. Exits 0 (skipped) on any other bash.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
case "$(/bin/bash --version | head -1)" in
  *"version 3.2"*) ;;
  *) echo "bash32: /bin/bash is not 3.2, skipped"; exit 0 ;;
esac
command -v jq >/dev/null || { echo "bash32: needs jq" >&2; exit 1; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/tmp"
cat >"$tmp/bin/curl" <<'EOS'
#!/bin/bash
echo "curl $*" >>"$CALLS"
url=""; for a in "$@"; do case "$a" in https://*) url="$a" ;; esac; done
body="$(cat)"
case "$url" in
  */api/auth/login) echo '{"token":"SESSION-TOK"}' ;;
  */api/auth/pat/create) echo '{"id":"PAT-ID-7","token":"PAT-TOK-XYZ"}' ;;
  */api/auth/pat/revoke|*/api/auth/logout) echo '{}' ;;
  */mcp) txt='{"rows":[[1],[6],[7]]}'  # wrong nations: the check must FAIL
         jq -cn --arg t "$txt" '{jsonrpc:"2.0",id:1,result:{content:[{type:"text",text:$t}],isError:false}}' ;;
esac
EOS
chmod +x "$tmp/bin/curl"
out="$(CALLS="$tmp/calls" TMPDIR="$tmp/tmp" PATH="$tmp/bin:$PATH" /bin/bash -c '
  HERE="'"$ROOT"'"; QOD_SMOKE_DOMAIN=qod.test; R_QOD_DEMO_ANALYST_PASSWORD=pw-S3cr3t
  . "$HERE/smoke/lib.sh"; . "$HERE/smoke/clients.sh"
  c4_mcp; echo "rc=$?"' 2>&1)" || true
grep -q '^rc=[1-9]' <<<"$out" || { echo "bash32: the failing C4 path did not fail: $out"; exit 1; }
grep -q 'pat/revoke' "$tmp/calls" || { echo "bash32: PAT was NOT revoked on the failure path"; exit 1; }
if ls "$tmp/tmp"/qod-smoke-hdr.* >/dev/null 2>&1; then echo "bash32: header file with the PAT left behind"; exit 1; fi
if grep -qE 'pw-S3cr3t|SESSION-TOK|PAT-TOK-XYZ' "$tmp/calls"; then echo "bash32: secret on curl argv"; exit 1; fi
echo "bash32: ok"
