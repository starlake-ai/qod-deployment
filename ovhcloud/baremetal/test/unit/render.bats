load helpers
setup() {
  setup_common
  . "$BM/lib/common.sh"; . "$BM/lib/render.sh"
  load_env_file "$BM/test/fixtures/qod.env.valid"
}
teardown() { teardown_common; }

@test "firewall sets render as nft defines" {
  export QOD_DEPLOY_ADMIN_CIDRS="203.0.113.4/32 198.51.100.0/24"
  run render_firewall_sets
  [[ "$output" == *"define ADMIN_CIDRS = { 203.0.113.4/32, 198.51.100.0/24 }"* ]]
  [[ "$output" == *"define CLIENT_CIDRS = { 0.0.0.0/0 }"* ]]
}

@test "untagged vRack puts the address on the NIC" {
  run render_vrack_netplan
  [[ "$output" == *"enp2s0f1:"* ]]
  [[ "$output" == *"- 10.20.0.50/16"* ]]
  [[ "$output" != *"vlans:"* ]]
}

@test "tagged vRack renders a vlan" {
  export QOD_DEPLOY_VRACK_VLAN=42
  run render_vrack_netplan
  [[ "$output" == *"vlans:"* ]]
  [[ "$output" == *"vrack42:"* ]]
  [[ "$output" == *"id: 42"* ]]
  [[ "$output" == *"link: enp2s0f1"* ]]
}

@test "caddy env carries no secret" {
  run render_caddy_env
  [ "$output" = $'QOD_DEPLOY_DOMAIN=qod.example.com\nQOD_DEPLOY_ACME_EMAIL=ops@example.com' ]
}

@test "version drop-in pins QOD_VERSION" {
  run render_version_dropin 0.9.11
  [[ "$output" == *"[Service]"* ]]
  [[ "$output" == *"Environment=QOD_VERSION=0.9.11"* ]]
}

@test "firewall.nft opens exactly the spec ports" {
  f="$BM/firewall.nft"
  grep -q 'policy drop' "$f"
  grep -q 'include "/etc/qod/firewall-sets.nft"' "$f"
  grep -q 'tcp dport 22 ip saddr \$ADMIN_CIDRS accept' "$f"
  grep -q 'tcp dport 443 accept' "$f"
  grep -q 'tcp dport { 31338, 9494 } ip saddr \$CLIENT_CIDRS accept' "$f"
  ! grep -qE 'dport[^;]*(20900|80[^0-9]|2190[0-9]|9090|3000)' "$f"
}
