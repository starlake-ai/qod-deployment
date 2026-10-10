# Shared bats setup: a temp root, a stub bin dir first on PATH, and a call log.
setup_common() {
  export BM=/code
  TMP="$(mktemp -d)"
  export TMP QOD_ROOT="$TMP/root" QOD_SKIP_CHOWN=1
  mkdir -p "$QOD_ROOT" "$TMP/bin"
  export PATH="$TMP/bin:$PATH"
  export CALLS="$TMP/calls.log"
  : >"$CALLS"
}
teardown_common() { rm -rf "$TMP"; }

# stub NAME [EXIT_CODE] [STDOUT]: record each call's argv into $CALLS.
stub() {
  local name="$1" code="${2:-0}" out="${3:-}"
  cat >"$TMP/bin/$name" <<EOS
#!/usr/bin/env bash
echo "$name \$*" >>"$CALLS"
printf '%s' "$out"
exit $code
EOS
  chmod +x "$TMP/bin/$name"
}
