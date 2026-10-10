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

# P1 and D1 failing paths: the EXIT traps must still run under bash 3.2 (temp dir removed, smoke table dropped).
mkdir -p "$tmp/bin2" "$tmp/tmp2"
printf 'print(1)\n' >"$tmp/lt.py"
printf 'Queries OK:       1197\nQueries failed:   3\n' >"$tmp/lt.out"
cat >"$tmp/bin2/curl" <<'EOS'
#!/bin/bash
out=""; prev=""; for a in "$@"; do [ "$prev" = -o ] && out="$a"; prev="$a"; done
cat "$LT_PY" >"$out"
EOS
cat >"$tmp/bin2/uv" <<'EOS'
#!/bin/bash
cat "$LT_OUT"
EOS
cat >"$tmp/bin2/uvx" <<'EOS'
#!/bin/bash
echo "uvx $*" >>"$CALLS2"
case "$*" in *"CREATE OR REPLACE"*) exit 1 ;; esac
printf 'x\n5/25/150000\n'
EOS
chmod +x "$tmp/bin2/curl" "$tmp/bin2/uv" "$tmp/bin2/uvx"
out="$(LT_PY="$tmp/lt.py" LT_OUT="$tmp/lt.out" CALLS2="$tmp/calls2" TMPDIR="$tmp/tmp2" PATH="$tmp/bin2:$PATH" /bin/bash -c '
  HERE="'"$tmp"'"; P1_RESULTS_DIR="'"$tmp"'/res"; QOD_SMOKE_DOMAIN=qod.test; R_QOD_ADMIN_PASSWORD=adm-S3cr3t
  R_QOD_ADMIN_USERNAME=admin; R_QOD_API_KEY=k; TUNNEL_PORT=1
  . "'"$ROOT"'/smoke/lib.sh"; . "'"$ROOT"'/smoke/state.sh"; . "'"$ROOT"'/smoke/clients.sh"; . "'"$ROOT"'/smoke/data.sh"; . "'"$ROOT"'/smoke/perf.sh"
  LOADTEST_SHA256="$(sha256_of "'"$tmp"'/lt.py")"
  (p1_loadtest; echo "p1rc=$?")
  (d1_time_travel; echo "d1rc=$?")' 2>&1)" || true
grep -q '^p1rc=[1-9]' <<<"$out" || { echo "bash32: failing P1 path did not fail: $out"; exit 1; }
if ls "$tmp/tmp2"/tmp.* >/dev/null 2>&1; then echo "bash32: P1 temp dir left behind"; exit 1; fi
ls "$tmp"/res/perf-*.txt >/dev/null 2>&1 || { echo "bash32: P1 raw output not saved"; exit 1; }
grep -q '^d1rc=[1-9]' <<<"$out" || { echo "bash32: failing D1 path did not fail: $out"; exit 1; }
grep -q 'DROP TABLE IF EXISTS tpch1.smoke_tt' "$tmp/calls2" || { echo "bash32: D1 cleanup trap did not run"; exit 1; }
echo "bash32: ok"
