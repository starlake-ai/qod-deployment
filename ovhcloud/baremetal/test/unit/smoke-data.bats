load helpers
setup() {
  setup_common
  . "$BM/smoke/lib.sh"; . "$BM/smoke/state.sh"; . "$BM/smoke/data.sh"
  QOD_SMOKE_HOST=u@h QOD_SMOKE_DOMAIN=qod.test TUNNEL_PORT=1
  R_QOD_API_KEY=API-KEY-SECRET R_QOD_ADMIN_USERNAME=admin R_QOD_ADMIN_PASSWORD='adm-S3cr3t'
  R_QOD_MANAGED_STORE_BUCKET=bkt
  export WAIT_STEP=0 D2_SETTLE=0 D2_TIMEOUT=3
  FAILS=0 ONLY=""
  export ST="$TMP/st"; mkdir -p "$ST"
  echo 9 >"$ST/snap"; echo 0 >"$ST/rows"; echo none >"$ST/state"; : >"$ST/ssh-n"
  cat >"$TMP/bin/uvx" <<'EOS'
#!/usr/bin/env bash
echo "uvx $*" >>"$CALLS"
echo "env QOD_PASSWORD=${QOD_PASSWORD:+set} QOD_API_KEY=${QOD_API_KEY:+set}" >>"$CALLS.env"
shift 2
bump() { echo $(( $(cat "$ST/snap") + 1 )) >"$ST/snap"; }
csv() { printf 'count_star()\n%s\n' "$1"; }
if [ "$1" = sql ]; then
  case "$2" in
    "CREATE OR REPLACE TABLE tpch1.smoke_tt"*) echo 100 >"$ST/rows"; echo live >"$ST/state"; bump ;;
    "DELETE FROM tpch1.smoke_tt"*) echo 50 >"$ST/rows"; bump ;;
    "SELECT count(*) FROM tpch1.smoke_tt AT (VERSION =>"*) csv 100 ;;
    "SELECT count(*) FROM tpch1.smoke_tt"*)
      [ "$(cat "$ST/state")" = live ] || { echo "table not found" >&2; exit 1; }; csv "$(cat "$ST/rows")" ;;
    "DROP TABLE IF EXISTS tpch1.smoke_tt") echo dropped >"$ST/state" ;;
    "DROP TABLE tpch1.smoke_tt") echo dropped >"$ST/state"; bump ;;
    "SELECT concat_ws"*)
      if [ -n "${DRIFT:-}" ] && [ -f "$ST/restored" ]; then printf 'x\n5/25/149999\n'; else printf 'x\n5/25/150000\n'; fi ;;
    *) ;;
  esac
  exit 0
fi
case "$*" in
  *"catalog snapshots"*) echo "[{\"snapshotId\": $(cat "$ST/snap")}, {\"snapshotId\": 3}]" ;;
  "tag create"*) echo "$*" | sed 's/.*--name \([^ ]*\).*/\1/' >"$ST/tag"; echo "$*" | sed 's/.*--snapshot-id \([0-9]*\).*/\1/' >"$ST/tagsnap" ;;
  *"catalog tags"*) echo "[{\"name\":\"$(cat "$ST/tag")\",\"snapshotId\":$(cat "$ST/tagsnap")}]" ;;
  "catalog undrop"*) echo live >"$ST/state"; bump ;;
  *"catalog restore"*)
    case "$*" in
      *--dry-run*) echo "{\"toSnapshot\":$(cat "$ST/tagsnap"),\"currentSnapshot\":$(cat "$ST/snap"),\"dryRun\":true}" ;;
      *--yes*) echo 100 >"$ST/rows"; touch "$ST/restored"; bump; echo "{\"toSnapshot\":1,\"newSnapshot\":$(cat "$ST/snap"),\"dryRun\":false}" ;;
      *) exit 9 ;;
    esac ;;
  "tag delete"*) ;;
  *"database list"*) echo '[{"name":"demo_tpch","dataPath":"s3://bkt/pfx-1/"}]' ;;
  *"maintenance policy"*) echo '{"rows":[],"effective":{"cleanupGraceDays":1,"retentionDays":7}}' ;;
  *"maintenance run "*) echo '{"id":42}' ;;
  *"maintenance runs"*) cat "$ST/runs.json" ;;
esac
exit 0
EOS
  chmod +x "$TMP/bin/uvx"
  : >"$CALLS.env"
  # ssh stub: logs argv and stdin; managed-prefix stats come from $ST/stats-1 and $ST/stats-2.
  cat >"$TMP/bin/ssh" <<'EOS'
#!/usr/bin/env bash
echo "ssh $*" >>"$CALLS"
cat >>"$CALLS.stdin"
n=$(( $(cat "$ST/ssh-n" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$ST/ssh-n"
cat "$ST/stats-$n"
EOS
  chmod +x "$TMP/bin/ssh"
  : >"$CALLS.stdin"
}
teardown() { teardown_common; }

@test "snapshot_id_from_json picks the highest numeric snapshotId and ignores noise" {
  [ "$(snapshot_id_from_json <<<'[{"snapshotId": 12}, {"snapshotId": 7}]')" = 12 ]
  [ -z "$(snapshot_id_from_json <<<'[]')" ]
  [ -z "$(snapshot_id_from_json <<<'{"error":"x"}')" ]
}

@test "stats_from_output parses the STATS line and fails without one" {
  [ "$(stats_from_output <<<$'noise\nSTATS 12 3456')" = "12 3456" ]
  run stats_from_output <<<"STATS x y"
  [ "$status" -ne 0 ]
}

@test "d2_verdict: shrink passes, nothing eligible skips with 77 and the time, eligible but unshrunk fails, failed runs fail" {
  run d2_verdict succeeded 10 1000 4 400 0 0 "" ""
  [ "$status" -eq 0 ]
  run d2_verdict succeeded 10 1000 10 1000 0 0 "2026-10-12 03:00:00" ""
  [ "$status" -eq 77 ]
  [[ "$output" == *"2026-10-12 03:00:00 UTC"* ]]
  run d2_verdict succeeded 10 1000 10 1000 3 3 "" ""
  [ "$status" -eq 1 ]
  [[ "$output" == *"silent no-op"* ]]
  run d2_verdict succeeded 10 1000 10 1000 0 2 "" ""
  [ "$status" -eq 1 ]
  run d2_verdict failed 10 1000 4 400 0 0 "" "boom"
  [ "$status" -eq 1 ]
  [[ "$output" == *"boom"* ]]
  run d2_verdict partial 10 1000 4 400 0 0 "" "pinned"
  [ "$status" -eq 1 ]
}

@test "d2_verdict: with eligible files, a shrink passes only if the eligible count went down" {
  run d2_verdict succeeded 10 1000 4 400 3 3 "" ""
  [ "$status" -eq 1 ]
  [[ "$output" == *"eligible files did not go down (before: 3, after: 3)"* ]]
  run d2_verdict succeeded 10 1000 4 400 0 2 "" ""
  [ "$status" -eq 1 ]
  run d2_verdict succeeded 10 1000 4 400 3 1 "" ""
  [ "$status" -eq 0 ]
  run d2_verdict succeeded 10 1000 4 400 3 0 "" ""
  [ "$status" -eq 0 ]
  [[ "$output" == *"eligible files 3 -> 0"* ]]
}

@test "D2 FAILs when the prefix shrank but the eligible files were left untouched" {
  prep_d2 "ELIGIBILITY 4 6 2026-10-10 03:00:00" "10 1000" "8 800" "ELIGIBILITY 4 6 2026-10-10 03:00:00" "$OK_RUN"
  run check D2 "d2" d2_maintenance
  [[ "$output" == FAIL*"did not go down"* ]]
}

@test "D1 passes, restores one table by tag, leaves the demo data alone and cleans up" {
  run check D1 "d1" d1_time_travel
  [[ "$output" == PASS* ]]
  grep -q "tag create --tenant demo --db demo_tpch --name smoke-tt-[0-9]* --snapshot-id 10" "$CALLS"
  grep -q "catalog undrop --tenant demo --db demo_tpch --schema tpch1 --table smoke_tt" "$CALLS"
  grep -q "catalog restore --tenant demo --db demo_tpch --schema tpch1 --table smoke_tt --to smoke-tt-[0-9]* --dry-run" "$CALLS"
  grep -q "catalog restore --tenant demo --db demo_tpch --schema tpch1 --table smoke_tt --to smoke-tt-[0-9]* --yes" "$CALLS"
  # every restore is table scoped; nothing writes to a demo table
  ! grep "catalog restore" "$CALLS" | grep -vq -- "--table smoke_tt"
  ! grep -E "(DELETE FROM|DROP TABLE|INSERT INTO|CREATE OR REPLACE TABLE) tpch1\.(region|nation|customer|orders|lineitem)" "$CALLS"
  grep -q "DROP TABLE IF EXISTS tpch1.smoke_tt" "$CALLS"
  grep -q "tag delete --tenant demo --db demo_tpch --name smoke-tt-" "$CALLS"
}

@test "D1 fails when the demo data changed, and still drops the table and the tag" {
  DRIFT=1 run check D1 "d1" d1_time_travel
  [[ "$output" == FAIL*"demo data changed"* ]]
  grep -q "DROP TABLE IF EXISTS tpch1.smoke_tt" "$CALLS"
  grep -q "tag delete" "$CALLS"
}

@test "D1 fails and cleans up when the tag cannot be created" {
  # make 'tag create' fail by wrapping the stub
  mv "$TMP/bin/uvx" "$TMP/bin/uvx-real"
  cat >"$TMP/bin/uvx" <<'EOS'
#!/usr/bin/env bash
case "$*" in *"tag create"*) echo "uvx $*" >>"$CALLS"; exit 1 ;; esac
exec uvx-real "$@"
EOS
  chmod +x "$TMP/bin/uvx"
  run check D1 "d1" d1_time_travel
  [[ "$output" == FAIL*"tag create failed"* ]]
  grep -q "DROP TABLE IF EXISTS tpch1.smoke_tt" "$CALLS"
  grep -q "tag delete" "$CALLS"
}

@test "D1 keeps secrets off every argv and passes them through the environment" {
  run check D1 "d1" d1_time_travel
  ! grep -qE "adm-S3cr3t|API-KEY-SECRET" "$CALLS"
  grep -q "QOD_PASSWORD=set" "$CALLS.env"
  grep -q "QOD_API_KEY=set" "$CALLS.env"
}

prep_d2() { # prep_d2 ELIG_BEFORE STATS1 STATS2 ELIG_AFTER RUNS_JSON ; ssh call order: elig, stats, stats, elig
  printf '%s\n' "$1" >"$ST/stats-1"; printf 'STATS %s\n' "$2" >"$ST/stats-2"
  printf 'STATS %s\n' "$3" >"$ST/stats-3"; printf '%s\n' "$4" >"$ST/stats-4"; printf '%s\n' "$5" >"$ST/runs.json"
}
OK_RUN='[{"id":42,"status":"succeeded","filesCleaned":6,"bytesReclaimed":600}]'

@test "D2 passes when the managed prefix shrinks, measures only that prefix, no credential on argv" {
  prep_d2 "ELIGIBILITY 4 6 2026-10-10 03:00:00" "10 1000" "4 400" "ELIGIBILITY 0 2 2026-10-11 03:00:00" "$OK_RUN"
  run check D2 "d2" d2_maintenance
  [[ "$output" == PASS* ]]
  [[ "$output" == *"10 objs/1000 B -> 4 objs/400 B"* ]]
  grep -q "ssh .* sudo bash -s -- 'pfx-1/'" "$CALLS"
  grep -q "ssh .* sudo bash -s -- 'demo_tpch' 1 7" "$CALLS"
  grep -q -- "--prefix \"\$1\"" "$CALLS.stdin"
  grep -q "ducklake_files_scheduled_for_deletion" "$CALLS.stdin"
  ! grep -qE "adm-S3cr3t|API-KEY-SECRET|R_QOD_MANAGED_STORE" "$CALLS" "$CALLS.stdin"
  # the maintenance policy is only read, never written
  ! grep -q "policy-upsert" "$CALLS"
  grep -q "DROP TABLE IF EXISTS tpch1.smoke_maint" "$CALLS"
}

@test "D2 SKIPs with the earliest eligible UTC time when nothing is old enough" {
  prep_d2 "ELIGIBILITY 0 3 2026-10-12 03:00:00" "10 1000" "10 1000" "ELIGIBILITY 0 3 2026-10-12 03:00:00" "$OK_RUN"
  run check D2 "d2" d2_maintenance
  [[ "$output" == SKIP\ D2* ]]
  [[ "$output" == *"2026-10-12 03:00:00 UTC"* ]]
}

@test "D2 ignores run counters: counters claiming cleanup with nothing eligible is a SKIP, not a FAIL" {
  prep_d2 "ELIGIBILITY 0 5 2026-10-12 03:00:00" "10 1000" "10 1000" "ELIGIBILITY 0 5 2026-10-12 03:00:00" '[{"id":42,"status":"succeeded","filesCleaned":5,"bytesReclaimed":900}]'
  run check D2 "d2" d2_maintenance
  [[ "$output" == SKIP\ D2* ]]
}

@test "D2 FAILs when files were eligible and the prefix did not shrink" {
  prep_d2 "ELIGIBILITY 4 6 2026-10-10 03:00:00" "10 1000" "10 1000" "ELIGIBILITY 4 6 2026-10-10 03:00:00" "$OK_RUN"
  run check D2 "d2" d2_maintenance
  [[ "$output" == FAIL*"silent no-op"* ]]
}

@test "D2 FAILs on a failed run and on a run that never finishes, and still drops its table" {
  prep_d2 "ELIGIBILITY 0 0 x" "10 1000" "10 1000" "ELIGIBILITY 0 0 x" '[{"id":42,"status":"failed","error":"cleanup: boom"}]'
  run check D2 "d2" d2_maintenance
  [[ "$output" == FAIL*"cleanup: boom"* ]]
  grep -q "DROP TABLE IF EXISTS tpch1.smoke_maint" "$CALLS"
  : >"$CALLS"; echo 0 >"$ST/ssh-n"
  prep_d2 "ELIGIBILITY 0 0 x" "10 1000" "10 1000" "ELIGIBILITY 0 0 x" '[{"id":42,"status":"running"}]'
  run check D2 "d2" d2_maintenance
  [[ "$output" == FAIL*"did not finish"* ]]
  grep -q "DROP TABLE IF EXISTS tpch1.smoke_maint" "$CALLS"
}
