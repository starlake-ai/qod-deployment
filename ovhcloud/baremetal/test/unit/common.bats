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

@test "ensure_pkgs installs only missing packages, after apt-get update" {
  stub dpkg 0
  stub dpkg-query 1
  stub apt-get 0
  CHANGED=0
  ensure_pkgs jq nftables
  grep -q "apt-get update -qq" "$CALLS"
  grep -q "apt-get install -y --no-install-recommends jq nftables" "$CALLS"
  [ "$CHANGED" -eq 1 ]
}

@test "ensure_pkgs does nothing when all present" {
  stub dpkg 0
  stub dpkg-query 0 installed
  stub apt-get 0
  CHANGED=0
  ensure_pkgs jq
  ! grep -q "apt-get" "$CALLS"
  [ "$CHANGED" -eq 0 ]
}

@test "ensure_pkgs treats a half-installed package as missing" {
  stub dpkg 0
  stub dpkg-query 0 half-installed
  stub apt-get 0
  CHANGED=0
  ensure_pkgs jq
  grep -q "apt-get install -y --no-install-recommends jq" "$CALLS"
  [ "$CHANGED" -eq 1 ]
}

@test "ensure_pkgs repairs an interrupted dpkg first" {
  stub dpkg 0 "jq half-configured"
  stub dpkg-query 0 installed
  stub apt-get 0
  CHANGED=0
  ensure_pkgs jq
  grep -q "dpkg --configure -a" "$CALLS"
  [ "$CHANGED" -eq 1 ]
}

@test "ssh_peer_ips parses v4, v6 and mapped v6 peers" {
  stub who 0
  stub ss 0 "0 0 192.0.2.10:22 203.0.113.4:51234
0 0 [2001:db8::10]:22 [2001:db8:1::5]:40000
0 0 [::ffff:192.0.2.10]:22 [::ffff:198.51.100.7]:40001"
  unset SSH_CONNECTION SSH_CLIENT
  run ssh_peer_ips
  [ "$status" -eq 0 ]
  [[ "$output" == *203.0.113.4* ]]
  [[ "$output" == *2001:db8:1::5* ]]
  [[ "$output" == *198.51.100.7* ]]
  [[ "$output" != *ffff* ]]
  [ "$(echo "$output" | wc -l)" -eq 3 ]
}

@test "ssh_peer_ips adds SSH_CONNECTION and prints nothing without peers" {
  stub who 0
  stub ss 0 ""
  unset SSH_CONNECTION SSH_CLIENT
  run ssh_peer_ips
  [ -z "$output" ]
  SSH_CONNECTION="198.51.100.9 5000 192.0.2.10 22" run ssh_peer_ips
  [ "$output" = 198.51.100.9 ]
}
