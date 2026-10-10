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
  grep -q "update -qq" "$CALLS"
  grep -q "install -y --no-install-recommends jq nftables" "$CALLS"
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
  grep -q "install -y --no-install-recommends jq" "$CALLS"
  [ "$CHANGED" -eq 1 ]
}

@test "ensure_pkgs repairs an interrupted dpkg first" {
  stub flock 0
  stub dpkg 0 "jq half-configured"
  stub dpkg-query 0 installed
  stub apt-get 0
  CHANGED=0
  ensure_pkgs jq
  grep -q "dpkg --configure -a" "$CALLS"
  [ "$CHANGED" -eq 1 ]
}

# Fake /proc: sshd_proc PID CMDLINE
sshd_proc() { mkdir -p "$QOD_PROC_ROOT/$1"; printf '%s' "$2" >"$QOD_PROC_ROOT/$1/cmdline"; }
peer_setup() {
  export QOD_PROC_ROOT="$TMP/proc"; mkdir -p "$QOD_PROC_ROOT"
  unset SSH_CONNECTION SSH_CLIENT
}

@test "ssh_peer_ips keeps authenticated peers, normalises v4, v6, mapped, zone" {
  peer_setup
  sshd_proc 101 "sshd: alice@pts/0"
  sshd_proc 102 "sshd: bob@notty"
  sshd_proc 103 "sshd: carol@pts/1"
  sshd_proc 104 "sshd: dave@pts/2"
  stub ss 0 '0 0 192.0.2.10:22 203.0.113.4:51234 users:((sshd,pid=101,fd=4))
0 0 [2001:db8::10]:22 [2001:db8:1::5]:40000 users:((sshd,pid=102,fd=4))
0 0 [::ffff:192.0.2.10]:22 [::ffff:198.51.100.7]:40001 users:((sshd,pid=103,fd=4))
0 0 [fe80::10]:22 [fe80::1]%eno1:40002 users:((sshd,pid=104,fd=4))'
  run ssh_peer_ips
  [ "$status" -eq 0 ]
  [[ "$output" == *203.0.113.4* ]]
  [[ "$output" == *2001:db8:1::5* ]]
  [[ "$output" == *198.51.100.7* ]]
  [[ "$output" == *fe80::1* ]]
  [[ "$output" != *ffff* && "$output" != *eno1* ]]
  [ "$(echo "$output" | wc -l)" -eq 4 ]
}

@test "ssh_peer_ips ignores pre-auth scanner connections" {
  peer_setup
  sshd_proc 201 "sshd: unknown [net]"
  sshd_proc 202 "sshd: unknown [priv]"
  sshd_proc 203 "sshd: [accepted]"
  sshd_proc 204 "sshd: root [preauth]"
  stub ss 0 '0 0 192.0.2.10:22 198.51.100.66:1111 users:((sshd,pid=201,fd=4),(sshd,pid=202,fd=4))
0 0 192.0.2.10:22 198.51.100.67:1112 users:((sshd,pid=203,fd=4))
0 0 192.0.2.10:22 198.51.100.68:1113 users:((sshd,pid=204,fd=4))
0 0 192.0.2.10:22 198.51.100.69:1114'
  run ssh_peer_ips
  [ -z "$output" ]
}

@test "ssh_peer_ips picks SSH_CONNECTION from an ancestor environ" {
  peer_setup
  stub ss 0 ""
  mkdir -p "$QOD_PROC_ROOT/$$" "$QOD_PROC_ROOT/200" "$QOD_PROC_ROOT/150"
  echo "$$ (bash) S 150 1 1" >"$QOD_PROC_ROOT/$$/stat"
  printf 'A=b\0' >"$QOD_PROC_ROOT/$$/environ"
  echo "150 (sudo) S 200 1 1" >"$QOD_PROC_ROOT/150/stat"
  printf 'SSH_CONNECTION=198.51.100.9 5000 192.0.2.10 22\0X=y\0' >"$QOD_PROC_ROOT/150/environ"
  echo "200 (sshd) S 1 1 1" >"$QOD_PROC_ROOT/200/stat"
  run ssh_peer_ips
  [ "$output" = 198.51.100.9 ]
}

@test "ssh_peer_ips warns and fails closed on an unparseable peer" {
  peer_setup
  sshd_proc 301 "sshd: erin@pts/3"
  stub ss 0 '0 0 192.0.2.10:22 weird-peer users:((sshd,pid=301,fd=4))'
  run ssh_peer_ips
  [[ "$output" == *"cannot parse SSH peer address 'weird-peer'"* ]]
  [[ "$output" == *weird-peer* ]]
}

@test "ssh_peer_ips accepts OpenSSH 9.8+ sshd-session processes, still ignores their pre-auth ones" {
  peer_setup
  sshd_proc 401 "sshd-session: frank@pts/4"
  sshd_proc 402 "sshd-session: grace@notty"
  sshd_proc 403 "sshd-session: unknown [priv]"
  sshd_proc 404 "sshd-session: root [preauth]"
  stub ss 0 '0 0 192.0.2.10:22 203.0.113.40:5001 users:(("sshd-session",pid=401,fd=4))
0 0 192.0.2.10:22 203.0.113.41:5002 users:(("sshd-session",pid=402,fd=4))
0 0 192.0.2.10:22 198.51.100.70:5003 users:(("sshd-session",pid=403,fd=4))
0 0 192.0.2.10:22 198.51.100.71:5004 users:(("sshd-session",pid=404,fd=4))'
  run ssh_peer_ips
  [ "$status" -eq 0 ]
  [[ "$output" == *203.0.113.40* && "$output" == *203.0.113.41* ]]
  [[ "$output" != *198.51.100.7* ]]
  [ "$(echo "$output" | wc -l)" -eq 2 ]
}

@test "with_policy_rc_guard blocks service starts during the command and removes its own file" {
  run with_policy_rc_guard bash -c '"$QOD_ROOT/usr/sbin/policy-rc.d"; echo "policy=$?"'
  [ "$status" -eq 0 ]
  [[ "$output" == *"policy=101"* ]]
  [ ! -e "$QOD_ROOT/usr/sbin/policy-rc.d" ]
}

@test "with_policy_rc_guard keeps a policy-rc.d it did not create" {
  mkdir -p "$QOD_ROOT/usr/sbin"; printf '#!/bin/sh\nexit 0\n' >"$QOD_ROOT/usr/sbin/policy-rc.d"
  with_policy_rc_guard true
  grep -q "exit 0" "$QOD_ROOT/usr/sbin/policy-rc.d"
}

@test "with_policy_rc_guard removes its file when the command fails under set -e" {
  run bash -c 'set -euo pipefail; . "$BM/lib/common.sh"; with_policy_rc_guard false; echo unreachable'
  [ "$status" -eq 1 ]
  [[ "$output" != *unreachable* ]]
  [ ! -e "$QOD_ROOT/usr/sbin/policy-rc.d" ]
}

@test "install.sh installs caddy and the other daemons under the policy-rc.d guard" {
  grep -A1 '^with_policy_rc_guard ensure_pkgs ' "$BM/install.sh" | grep -qw caddy
  [ "$(grep -cw caddy <(grep -E '^ *(with_policy_rc_guard )?ensure_pkgs|^  openjdk' "$BM/install.sh"))" -eq 1 ]
  grep -qE '^with_policy_rc_guard ensure_pkgs prometheus grafana' "$BM/observability/install-observability.sh"
}
