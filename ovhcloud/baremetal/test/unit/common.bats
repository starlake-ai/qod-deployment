load helpers
setup() { setup_common; . "$BM/lib/common.sh"; }
teardown() { teardown_common; }

@test "load_env_file exports values, strips quotes, ignores comments" {
  cat >"$TMP/e" <<'EOT'
# comment
A=plain

B="quoted value"
C='single $HOME'
D=has=equals
EOT
  load_env_file "$TMP/e"
  [ "$A" = plain ]; [ "$B" = "quoted value" ]; [ "$C" = 'single $HOME' ]; [ "$D" = has=equals ]
}

@test "install_content writes once, second identical write is a no-op" {
  CHANGED=0
  install_content /etc/qod/x 640 root:root <<<hello
  [ "$CHANGED" -eq 1 ]
  [ "$(cat "$QOD_ROOT/etc/qod/x")" = hello ]
  [ "$(stat -c %a "$QOD_ROOT/etc/qod/x")" = 640 ]
  install_content /etc/qod/x 640 root:root <<<hello
  [ "$CHANGED" -eq 1 ]
}

@test "install_content reports a mode-only change" {
  CHANGED=0
  install_content /etc/y 644 root:root <<<hi
  install_content /etc/y 600 root:root <<<hi
  [ "$CHANGED" -eq 2 ]
  [ "$(stat -c %a "$QOD_ROOT/etc/y")" = 600 ]
}

@test "ip_in_cidrs matches and rejects" {
  ip_in_cidrs 203.0.113.4 "198.51.100.0/24 203.0.113.0/28"
  ! ip_in_cidrs 192.0.2.1 "198.51.100.0/24 203.0.113.0/28"
}

@test "ensure_pkgs installs only missing packages" {
  stub dpkg 1
  stub apt-get 0
  CHANGED=0
  ensure_pkgs jq nftables
  grep -q "apt-get install -y --no-install-recommends jq nftables" "$CALLS"
  [ "$CHANGED" -eq 1 ]
}

@test "ensure_pkgs does nothing when all present" {
  stub dpkg 0
  stub apt-get 0
  CHANGED=0
  ensure_pkgs jq
  ! grep -q "apt-get install" "$CALLS"
  [ "$CHANGED" -eq 0 ]
}
