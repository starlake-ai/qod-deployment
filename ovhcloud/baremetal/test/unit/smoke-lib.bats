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
printf '# c\nQOD_API_KEY=k1\nQOD_ADMIN_PASSWORD="p w"\nQOD_ADMIN_USERNAME=admin\nQOD_PG_DBNAME=qod\nQOD_MANAGED_STORE_BUCKET=b\nbad-key=1\n'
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

@test "fetch_env lists every missing required key" {
  printf '#!/usr/bin/env bash\nprintf "QOD_API_KEY=k1\\n"\n' >"$TMP/bin/ssh"; chmod +x "$TMP/bin/ssh"
  QOD_SMOKE_HOST=x
  run fetch_env
  [ "$status" -ne 0 ]
  [[ "$output" == *"QOD_ADMIN_PASSWORD"* && "$output" == *"QOD_PG_DBNAME"* && "$output" == *"QOD_MANAGED_STORE_BUCKET"* ]]
  [[ "$output" != *"QOD_API_KEY"* ]]
}

@test "only filter matches the printed sub-check id" {
  ONLY="S2b"
  selected S2b; ! selected S2a; ! selected S1b
  ONLY="L3b"
  selected L3b disruptive; ! selected L3a disruptive
}

@test "INFO lines of a passing check are shown" {
  run check S1b "x" bash -c 'echo "INFO spill 0"; echo noise'
  [[ "${lines[0]}" == "PASS S1b x" && "${lines[1]}" == "INFO spill 0" && "${#lines[@]}" -eq 2 ]]
}

@test "close_tunnel kills the pid in the pidfile and is safe without one" {
  TUNNEL_PIDFILE="$TMP/tun.pid"
  close_tunnel
  sleep 30 & echo $! >"$TUNNEL_PIDFILE"; p=$!
  close_tunnel
  [ ! -f "$TUNNEL_PIDFILE" ]
  ! kill -0 "$p" 2>/dev/null
}

@test "host uses a connect timeout" {
  cat >"$TMP/bin/ssh" <<EOS
#!/usr/bin/env bash
echo "ssh \$*" >>"$CALLS"
EOS
  chmod +x "$TMP/bin/ssh"
  QOD_SMOKE_HOST=h host true
  grep -q 'ConnectTimeout=10' "$CALLS"
}

@test "a command exiting 77 is a SKIP with its last non-INFO line, not a failure" {
  out="$(check X9 "unverifiable" bash -c 'echo "INFO detail"; echo "cannot tell: reason here"; exit 77')"
  [[ "$out" == *"SKIP X9 unverifiable: cannot tell: reason here"* ]]
  [[ "$out" == *"INFO detail"* ]]
  [ "$FAILS" -eq 0 ]
}

# ssh stub printing $SSH_OUT and exiting $SSH_RC; argv logged.
ssh_says() {
  cat >"$TMP/bin/ssh" <<'EOS'
#!/usr/bin/env bash
echo "ssh $*" >>"$CALLS"
printf '%s\n' "$SSH_OUT"
exit "${SSH_RC:-0}"
EOS
  chmod +x "$TMP/bin/ssh"
}

@test "use_host_qod_version takes QOD_VERSION from the host's qod-manager unit" {
  ssh_says; export SSH_OUT="HOME=/var/lib/qod XDG_DATA_HOME=/var/lib/qod JAR_CACHE_DIR=/var/lib/qod/cache QOD_VERSION=0.9.12"
  QOD_SMOKE_HOST=h
  use_host_qod_version >"$TMP/out"
  [ "$QOD_PIN" = 0.9.12 ]
  [ "${QOD[2]}" = "qod@0.9.12" ]
  grep -q "0.9.12" "$TMP/out"
  grep -q "systemctl show -p Environment --value qod-manager" "$CALLS"
  # never reads the secret env file for this
  ! grep -q "qod.env" "$CALLS"
}

@test "use_host_qod_version falls back to the drop-in line and then to the constant" {
  ssh_says; export SSH_OUT="Environment=QOD_VERSION=0.9.13"
  QOD_SMOKE_HOST=h
  use_host_qod_version >/dev/null
  [ "$QOD_PIN" = 0.9.13 ]
  QOD_PIN=0.9.11; export SSH_OUT="" SSH_RC=255
  run use_host_qod_version
  [[ "$output" == *"WARN"*"0.9.11"* ]]
  use_host_qod_version >/dev/null
  [ "$QOD_PIN" = 0.9.11 ]
  [ "${QOD[2]}" = "qod@0.9.11" ]
}

@test "use_host_qod_version refuses a version that is not a plain release number" {
  ssh_says; export SSH_OUT='QOD_VERSION=0.9.12;touch$IFS/tmp/x'
  QOD_SMOKE_HOST=h QOD_PIN=0.9.11
  use_host_qod_version >/dev/null
  [ "$QOD_PIN" = 0.9.11 ]
}
