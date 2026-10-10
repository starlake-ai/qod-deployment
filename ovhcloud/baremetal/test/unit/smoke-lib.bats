load helpers
setup() { setup_common; . "$BM/smoke/lib.sh"; FAILS=0; ONLY=""; SKIP_DISRUPTIVE=0; }
teardown() { teardown_common; }

@test "check prints PASS and FAIL and counts failures" {
  run check X9 "true thing" true
  [[ "$output" == "PASS X9 true thing" ]]
  check X9 "false thing" false >/dev/null
  [ "$FAILS" -eq 1 ]
}

@test "check FAIL line carries the last output lines and never aborts under set -e" {
  set -e
  out="$(check X9 "bad" bash -c 'echo one; echo two; exit 1')"
  [[ "$out" == "FAIL X9 bad: one two "* ]]
}

@test "only filter selects by prefix" {
  ONLY="X,C2"
  selected X1; selected C2; ! selected C1; ! selected L1
}

@test "disruptive checks are skipped on request" {
  SKIP_DISRUPTIVE=1
  ! selected L3 disruptive
  selected X1
}

@test "skip prints a SKIP line" {
  run skip L4 "respawn" "no node"
  [[ "$output" == "SKIP L4 respawn: no node" ]]
}

@test "wait_until succeeds on a true command and times out on a false one" {
  WAIT_STEP=1
  wait_until 3 true
  ! wait_until 1 false
}

@test "first_int takes the first integer" {
  [ "$(echo 'count 25 rows 3' | first_int)" = 25 ]
}

@test "fetch_env loads R_ variables, strips quotes, skips comments" {
  cat >"$TMP/bin/ssh" <<'EOS'
#!/usr/bin/env bash
printf '# c\nQOD_API_KEY=k1\nQOD_ADMIN_PASSWORD="p w"\nQOD_ADMIN_USERNAME=admin\nbad-key=1\n'
EOS
  chmod +x "$TMP/bin/ssh"
  QOD_SMOKE_HOST=x fetch_env
  [ "$R_QOD_API_KEY" = k1 ]
  [ "$R_QOD_ADMIN_PASSWORD" = "p w" ]
}

@test "fetch_env fails when ssh fails" {
  printf '#!/usr/bin/env bash\nexit 255\n' >"$TMP/bin/ssh"; chmod +x "$TMP/bin/ssh"
  QOD_SMOKE_HOST=x
  ! fetch_env 2>/dev/null
}

@test "mgmt and sql_admin put secrets in the environment, not argv" {
  cat >"$TMP/bin/uvx" <<EOS
#!/usr/bin/env bash
echo "argv: \$*" >>"$CALLS"
echo "env: \$QOD_API_KEY \$QOD_PASSWORD" >>"$CALLS"
EOS
  chmod +x "$TMP/bin/uvx"
  R_QOD_API_KEY=KEYSECRET R_QOD_ADMIN_PASSWORD=PWSECRET R_QOD_ADMIN_USERNAME=admin
  QOD_SMOKE_DOMAIN=d.example
  mgmt tenant list
  sql_admin "SELECT 1" --csv
  grep -q '^argv: --quiet qod@0.9.11 tenant list$' "$CALLS"
  grep -q '^argv: --quiet qod@0.9.11 sql SELECT 1 --csv$' "$CALLS"
  ! grep '^argv:' "$CALLS" | grep -q 'SECRET'
  grep -q '^env: KEYSECRET ' "$CALLS"
  grep -q 'PWSECRET' "$CALLS"
}
