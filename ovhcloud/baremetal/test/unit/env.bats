load helpers
setup() {
  setup_common
  . "$BM/lib/common.sh"; . "$BM/lib/env.sh"
  load_env_file "$BM/test/fixtures/qod.env.valid"
}
teardown() { teardown_common; }

@test "valid fixture passes" {
  run validate_env
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "missing required var is reported" {
  unset QOD_PG_HOST
  run validate_env
  [ "$status" -ge 1 ]
  [[ "$output" == *"QOD_PG_HOST is not set"* ]]
}

@test "change-me placeholder is refused" {
  export QOD_PG_PASSWORD=change-me
  run validate_env
  [[ "$output" == *"QOD_PG_PASSWORD still holds the placeholder"* ]]
}

@test "inline comment in a value is refused" {
  export QOD_PG_PORT="20184   # use the port OVHcloud shows"
  run validate_env
  [[ "$output" == *"QOD_PG_PORT contains an inline comment"* ]]
}

@test "port 5432 and non-numeric port refused" {
  export QOD_PG_PORT=5432
  run validate_env
  [[ "$output" == *"QOD_PG_PORT is 5432"* ]]
  export QOD_PG_PORT=abc
  run validate_env
  [[ "$output" == *"QOD_PG_PORT must be numeric"* ]]
}

@test "security invariants enforced" {
  export QOD_ACL_ENABLED=false QOD_REQUIRE_ENCRYPTION=false QOD_ON_DEMAND_HOST=0.0.0.0 QOD_PG_EMBEDDED=true
  run validate_env
  [[ "$output" == *"QOD_ACL_ENABLED must be true"* ]]
  [[ "$output" == *"QOD_REQUIRE_ENCRYPTION must be true"* ]]
  [[ "$output" == *"QOD_ON_DEMAND_HOST must be 127.0.0.1"* ]]
  [[ "$output" == *"QOD_PG_EMBEDDED must not be true"* ]]
}

@test "secret length rules" {
  export QOD_SESSION_JWT_SECRET=short QOD_ADMIN_PASSWORD=short QOD_API_KEY=short
  run validate_env
  [[ "$output" == *"QOD_SESSION_JWT_SECRET must be at least 32"* ]]
  [[ "$output" == *"QOD_ADMIN_PASSWORD must be at least 12"* ]]
  [[ "$output" == *"QOD_API_KEY must be at least 20"* ]]
}

@test "demo and grafana passwords need 12 characters" {
  export QOD_DEMO_ANALYST_PASSWORD=short QOD_DEMO_ENGINEER_PASSWORD=short QOD_DEPLOY_GRAFANA_ADMIN_PASSWORD=short
  run validate_env
  [[ "$output" == *"QOD_DEMO_ANALYST_PASSWORD must be at least 12"* ]]
  [[ "$output" == *"QOD_DEMO_ENGINEER_PASSWORD must be at least 12"* ]]
  [[ "$output" == *"QOD_DEPLOY_GRAFANA_ADMIN_PASSWORD must be at least 12"* ]]
}

@test "heap above 2g refused" {
  export JAVA_OPTS="-Xmx4g"
  run validate_env
  [[ "$output" == *"JAVA_OPTS must set -Xmx2g or less"* ]]
}

@test "managed bucket must differ from data bucket" {
  export QOD_MANAGED_STORE_BUCKET=qod-demo-data
  run validate_env
  [[ "$output" == *"QOD_MANAGED_STORE_BUCKET must differ"* ]]
}

@test "admin cidrs cannot be open to the world" {
  export QOD_DEPLOY_ADMIN_CIDRS="0.0.0.0/0"
  run validate_env
  [[ "$output" == *"QOD_DEPLOY_ADMIN_CIDRS must not contain 0.0.0.0/0"* ]]
}

@test "admin cidrs cannot contain ::/0" {
  export QOD_DEPLOY_ADMIN_CIDRS="203.0.113.4/32 ::/0"
  run validate_env
  [[ "$output" == *"QOD_DEPLOY_ADMIN_CIDRS must not contain ::/0"* ]]
}

@test "mixed v4 and v6 cidrs are accepted" {
  export QOD_DEPLOY_ADMIN_CIDRS="203.0.113.4/32 2001:db8::/48"
  export QOD_DEPLOY_CLIENT_CIDRS="0.0.0.0/0 ::/0"
  run validate_env
  [ "$status" -eq 0 ]
}

@test "a malformed admin cidr is reported by name" {
  export QOD_DEPLOY_ADMIN_CIDRS="203.0.113.4/32 not-a-cidr"
  run validate_env
  [[ "$output" == *"ERROR: QOD_DEPLOY_ADMIN_CIDRS has an invalid CIDR: not-a-cidr"* ]]
}

@test "a malformed client cidr is reported by name" {
  export QOD_DEPLOY_CLIENT_CIDRS="10.0.0.0/33"
  run validate_env
  [[ "$output" == *"ERROR: QOD_DEPLOY_CLIENT_CIDRS has an invalid CIDR: 10.0.0.0/33"* ]]
}

@test "vlan must be a canonical integer 0..4094" {
  for bad in 00 4095 abc -1 "1 2"; do
    export QOD_DEPLOY_VRACK_VLAN="$bad"
    run validate_env
    [[ "$output" == *"QOD_DEPLOY_VRACK_VLAN must be an integer 0..4094"* ]] || { echo "accepted $bad"; false; }
  done
  for good in 0 42 4094; do
    export QOD_DEPLOY_VRACK_VLAN="$good"
    run validate_env
    [[ "$output" != *"QOD_DEPLOY_VRACK_VLAN"* ]] || { echo "rejected $good"; false; }
  done
}

@test "example declares exactly the required keys and fails validation untouched" {
  example_keys="$(grep -oE '^[A-Z0-9_]+=' "$BM/qod.env.example" | tr -d = | sort)"
  for v in $(printf '%s\n' "${QOD_REQUIRED_VARS[@]}"); do
    grep -qx "$v" <<<"$example_keys" || { echo "missing $v"; false; }
  done
  ! grep -E '^[A-Z0-9_]+=.* #' "$BM/qod.env.example"
  ( for v in "${QOD_REQUIRED_VARS[@]}"; do unset "$v"; done
    load_env_file "$BM/qod.env.example"; run validate_env; [ "$status" -ge 1 ] )
}

@test "example and fixture pin both PG admin database keys to postgres" {
  grep -qx 'QOD_PG_ADMIN_DB=postgres' "$BM/qod.env.example"
  grep -qx 'PG_ADMIN_DB=postgres' "$BM/qod.env.example"
  [ "$QOD_PG_ADMIN_DB" = postgres ] && [ "$PG_ADMIN_DB" = postgres ]
}

@test "JAVA_OPTS: the last -Xmx wins, like the JVM" {
  export JAVA_OPTS="-Xmx2g -Xmx8g"
  run validate_env
  [[ "$output" == *"JAVA_OPTS must set -Xmx2g or less"* ]]
  export JAVA_OPTS="-Xmx4g -Xmx2g"
  run validate_env
  [ "$status" -eq 0 ]
  export JAVA_OPTS="-XX:+UseG1GC -Xmx1536m -Dfoo=bar"
  run validate_env
  [ "$status" -eq 0 ]
  export JAVA_OPTS="-Xmx2g -Xmx3000m"
  run validate_env
  [[ "$output" == *"JAVA_OPTS must set -Xmx2g or less"* ]]
}

@test "admin cidrs: any /0 spelling is refused, client cidrs may be public" {
  for w in "::0/0" "0.0.0.0/00" "0:0::/0" "10.0.0.0/0"; do
    export QOD_DEPLOY_ADMIN_CIDRS="203.0.113.4/32 $w"
    run validate_env
    [[ "$output" == *"QOD_DEPLOY_ADMIN_CIDRS must not contain $w"* ]] || { echo "accepted $w: $output"; false; }
  done
  export QOD_DEPLOY_ADMIN_CIDRS="203.0.113.4/32" QOD_DEPLOY_CLIENT_CIDRS="::0/0 0.0.0.0/00"
  run validate_env
  [ "$status" -eq 0 ]
}

@test "values with a backslash, outer whitespace or a quote are refused by name, never by value" {
  local secret='pg-Secret-Value-123'
  export QOD_PG_PASSWORD="pg\\Secret-Value-123"
  run validate_env
  [[ "$output" == *"QOD_PG_PASSWORD contains a backslash"* ]]
  export QOD_PG_PASSWORD=" $secret"
  run validate_env
  [[ "$output" == *"QOD_PG_PASSWORD has leading or trailing whitespace"* ]]
  export QOD_PG_PASSWORD="$secret "
  run validate_env
  [[ "$output" == *"QOD_PG_PASSWORD has leading or trailing whitespace"* ]]
  export QOD_PG_PASSWORD="pg\"Secret-Value-123"
  run validate_env
  [[ "$output" == *"QOD_PG_PASSWORD contains a quote character"* ]]
  export QOD_PG_PASSWORD="pg'Secret-Value-123"
  run validate_env
  [[ "$output" == *"QOD_PG_PASSWORD contains a quote character"* ]]
  [[ "$output" != *"Secret-Value"* ]]
  export QOD_PG_PASSWORD="$secret" PG_ADMIN_DB="postgres "
  run validate_env
  [[ "$output" == *"PG_ADMIN_DB has leading or trailing whitespace"* ]]
}

@test "inner spaces stay allowed (CIDR lists, JAVA_OPTS)" {
  export QOD_DEPLOY_ADMIN_CIDRS="203.0.113.4/32 198.51.100.0/24" JAVA_OPTS="-Xms1g -Xmx2g"
  run validate_env
  [ "$status" -eq 0 ]
}
