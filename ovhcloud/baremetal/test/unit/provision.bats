load helpers
setup() {
  setup_common
  . "$BM/lib/common.sh"
  load_env_file "$BM/test/fixtures/qod.env.valid"
  PROVISION_SOURCE_ONLY=1 . "$BM/provision-demo.sh"
  set +u
}
teardown() { teardown_common; }

@test "qod_ensure treats 409 as already done" {
  cat >"$TMP/bin/qod" <<'EOT'
#!/usr/bin/env bash
echo "error: 409 conflict: tenant demo exists" >&2; exit 1
EOT
  chmod +x "$TMP/bin/qod"
  run qod_ensure tenant create demo
  [ "$status" -eq 0 ]
  [[ "$output" == *"exists"* ]]
}

@test "qod_ensure fails on other errors" {
  cat >"$TMP/bin/qod" <<'EOT'
#!/usr/bin/env bash
echo "error: 400 invalid: nope" >&2; exit 1
EOT
  chmod +x "$TMP/bin/qod"
  run qod_ensure tenant create demo
  [ "$status" -eq 1 ]
  [[ "$output" == *"400 invalid"* ]]
}

@test "json_has_name finds nested names and usernames" {
  json_has_name '{"items":[{"id":"1","name":"analyst"}]}' analyst
  json_has_name '[{"user":{"username":"alice"}}]' alice
  ! json_has_name '[{"name":"engineer"}]' analyst
}

@test "init sql carries budgets and spill dir, no credentials" {
  run init_sql_for 12 4
  [ "$output" = "SET memory_limit='12GB'; SET threads=4; SET temp_directory='/fastdisk/duckdb-tmp';" ]
}

@test "rbac template renders without leftover placeholders" {
  run render_rbac_sql
  [[ "$output" == *"CREATE ROW POLICY ON demo_tpch.tpch1.customer FOR ROLE analyst"* ]]
  [[ "$output" == *"CREATE COLUMN POLICY ON demo_tpch.tpch1.customer COLUMN c_phone FOR ROLE analyst"* ]]
  [[ "$output" != *"{{"* ]]
}

@test "load template points every table at the staging url" {
  run render_load_sql "s3://qod-demo-managed/qod-staging/tpch"
  [ "$(grep -c "read_parquet('s3://qod-demo-managed/qod-staging/tpch/" <<<"$output")" -eq 8 ]
  [[ "$output" != *"{{"* ]]
}

@test "user creation never puts a password on argv" {
  stub qod 0 '[]'
  ensure_user alice analyst QOD_DEMO_ANALYST_PASSWORD
  ! grep -q "Analyst-Pass-111" "$CALLS"
}

@test "admin_sql never puts the admin password in any argv" {
  stub env 0 ''
  stub qod 0 ''
  admin_sql "SELECT 1"
  admin_sql --file /dev/null
  ! grep -q "Admin-Password-789" "$CALLS"
  ! grep -q '^env ' "$CALLS"
  grep -q '^qod sql' "$CALLS"
}

@test "rbac repairs a partial first run: failed column policy is re-issued" {
  cat >"$TMP/bin/qod" <<'EOT'
#!/usr/bin/env bash
echo "qod $*" >>"$CALLS"
case "$*" in
  *"CREATE COLUMN POLICY"*)
    if [ ! -e "$TMP/failed-once" ]; then touch "$TMP/failed-once"; echo "error: 500 internal: boom" >&2; exit 1; fi ;;
  *"CREATE ROLE"*|*"CREATE ROW POLICY"*)
    if [ -e "$TMP/failed-once" ]; then echo "error: already exists: thing" >&2; exit 1; fi ;;
esac
exit 0
EOT
  chmod +x "$TMP/bin/qod"
  run ensure_rbac
  [ "$status" -ne 0 ]
  [[ "$output" == *"statement 4 failed"* ]]
  : >"$CALLS"
  run ensure_rbac
  [ "$status" -eq 0 ]
  [ "$(grep -c "CREATE COLUMN POLICY" "$CALLS")" -eq 1 ]
  [ "$(grep -c "GRANT DELETE" "$CALLS")" -eq 1 ]
  [ "$(grep -c "^qod sql" "$CALLS")" -eq 9 ]
}

@test "rbac statements hold no comments and split cleanly" {
  run rbac_statements
  [ "${#lines[@]}" -eq 9 ]
  [[ "$output" != *"--"*"Row policy"* ]]
  [[ "${lines[0]}" == "CREATE ROLE analyst" ]]
}

user_stub() { # user_stub PERMISSIONS_JSON
  cat >"$TMP/bin/qod" <<EOT
#!/usr/bin/env bash
echo "qod \$*" >>"$CALLS"
case "\$*" in
  *"user list"*) echo '[{"id":"u1","username":"alice","tenant":"demo"}]' ;;
  *"pool list"*) echo '[{"id":"p1","tenant":"demo","pool":"bi","minNodes":2}]' ;;
  *"pool permission list"*) echo '$1' ;;
esac
exit 0
EOT
  chmod +x "$TMP/bin/qod"
}

@test "existing user with pool access: role regranted, no GRANT CONNECT" {
  user_stub '{"permissions":[{"id":"g1","poolId":"p1","userId":"u1"}]}'
  ensure_user alice analyst QOD_DEMO_ANALYST_PASSWORD
  grep -q "GRANT ROLE analyst TO USER alice" "$CALLS"
  grep -q "pool permission list --tenant demo --user-id u1" "$CALLS"
  ! grep -q "GRANT CONNECT" "$CALLS"
  ! grep -q "CREATE USER" "$CALLS"
}

@test "existing user with pool access reports no change" {
  user_stub '{"permissions":[{"id":"g1","poolId":"p1","userId":"u1"}]}'
  run ensure_user alice analyst QOD_DEMO_ANALYST_PASSWORD
  [[ "$output" == *"exists: user alice"* ]]
  [[ "$output" == *"exists: pool access of alice"* ]]
  [[ "$output" != *"created:"* ]]
}

@test "a CREATE statement that executes is reported, a GRANT is not" {
  printf '#!/usr/bin/env bash\nexit 0\n' >"$TMP/bin/qod"; chmod +x "$TMP/bin/qod"
  run admin_stmt 3 "CREATE ROLE x"
  [ "$output" = "created: statement 3" ]
  run admin_stmt 4 "GRANT SELECT ON a.b.* TO ROLE x"
  [ -z "$output" ]
}

@test "existing user without pool access gets GRANT CONNECT" {
  user_stub '{"permissions":[]}'
  run ensure_user alice analyst QOD_DEMO_ANALYST_PASSWORD
  [[ "$output" == *"created: pool access of alice"* ]]
  [[ "$output" == *"exists: user alice"* ]]
  ensure_user alice analyst QOD_DEMO_ANALYST_PASSWORD >/dev/null
  grep -q "GRANT CONNECT ON POOL bi TO USER alice" "$CALLS"
}

@test "tenant-wide pool grant (null poolId) counts as present" {
  user_stub '{"permissions":[{"id":"g1","poolId":null,"userId":"u1"}]}'
  ensure_user alice analyst QOD_DEMO_ANALYST_PASSWORD
  ! grep -q "GRANT CONNECT" "$CALLS"
}

@test "probe: reload only on a definite does-not-exist error" {
  PROBE_SLEEP=0 PROBE_TRIES=2
  cat >"$TMP/bin/qod" <<'EOT'
#!/usr/bin/env bash
echo "error: Catalog Error: Table with name lineitem does not exist!" >&2; exit 1
EOT
  chmod +x "$TMP/bin/qod"
  rc=0; wait_probe || rc=$?
  [ "$rc" -eq 1 ]
  cat >"$TMP/bin/qod" <<'EOT'
#!/usr/bin/env bash
echo "error: connection refused" >&2; exit 1
EOT
  run wait_probe
  [ "$status" -ne 0 ]
  [[ "$output" == *"not reloading"* ]]
}

@test "probe: waits through startup errors until the pool answers" {
  PROBE_SLEEP=0 PROBE_TRIES=5
  cat >"$TMP/bin/qod" <<'EOT'
#!/usr/bin/env bash
n=$(cat "$TMP/n" 2>/dev/null || echo 0); echo $((n+1)) >"$TMP/n"
if [ "$n" -lt 2 ]; then echo "error: unavailable" >&2; exit 1; fi
exit 0
EOT
  chmod +x "$TMP/bin/qod"
  rc=0; wait_probe || rc=$?
  [ "$rc" -eq 0 ]
}
