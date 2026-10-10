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
