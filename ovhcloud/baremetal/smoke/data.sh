#!/usr/bin/env bash
# Section 9, "Data features". Runs from the operator workstation (macOS or Linux, bash 3.2).
# Works only on smoke-owned objects (tpch1.smoke_tt, tpch1.smoke_maint, a smoke tag); the demo
# TPC-H tables are never written. No secret on any command line: the S3 listing runs on the host
# through `sudo bash -s` (host_script from state.sh) which loads /etc/qod/qod.env there.
#
# QoD v0.9.11 facts this file relies on (file:line in the tag):
#   - `qod tag create --tenant --db --name --snapshot-id [--protected]`        cli/.../commands/tag.py:25-31
#   - `qod catalog undrop --tenant --db --schema --table [--as-name --from-snapshot]`
#                                                                   cli/.../commands/catalog.py:397-411
#   - `qod catalog restore --tenant --db --schema --table --to <snapshot id|tag> [--dry-run] [--yes]`
#     is TABLE level, not database wide (catalog.py:432-467; server runs one
#     CREATE OR REPLACE TABLE s.t AS SELECT * FROM s.t AT (VERSION => n), CatalogRestoreHandlers.scala:19,333);
#     `--yes` is a real flag (catalog.py:440); `--to` is all digits = snapshot id, else tag name
#     (CatalogRestoreHandlers.scala:81-85); a dry run with toSnapshot >= current is a no-op (:255).
#   - `qod catalog snapshots TENANT DB [--limit n] [--table schema.table]` is a REST read of the catalog,
#     newest first, JSON list with `snapshotId` (catalog.py:132-140, DuckLakeCatalogReader.scala:510-532,
#     Dtos.scala:1144). It replaces `ducklake_snapshots('<catalog>')`, so no catalog alias is assumed.
#   - time travel `FROM t AT (VERSION => n)` is accepted by the edge parser (SqlParser.scala:47-59).
#   - `qod maintenance policy-upsert` REJECTS retention/cleanup-grace/orphan-min-age below 1 day with
#     400 invalid_value (MaintenanceHandlers.scala:78-85), so files younger than a day can never be
#     reclaimed through the API (the old "--retention-days 0" smoke recipe is invalid on v0.9.11).
#   - `qod maintenance run --tenant --db [--scope --operations]` returns {"id": n} and enqueues a
#     manual run that does not require the policy to be enabled (MaintenanceHandlers.scala:294-331,
#     maintenance.py:86-98); `runs --limit n` lists entries with id, status (queued|running|succeeded|
#     failed|partial), filesCleaned, orphansDeleted, bytesReclaimed, error (Dtos.scala:1273-1303).
#     Counters are per step, not per file (MaintenanceRunner.scala:173-175,215).

# sql_scalar SQL: the single value a one-row, one-column query returns.
sql_scalar() {
  local out v
  out="$(sql_admin "$1" --csv 2>&1)" || { echo "query failed ($1): $(tail -1 <<<"$out")" >&2; return 1; }
  v="$(tail -1 <<<"$out" | tr -d '\r"')"
  [ -n "$v" ] || { echo "empty result for: $1" >&2; return 1; }
  printf '%s' "$v"
}

# snapshot_id_from_json: highest snapshotId in a `catalog snapshots` / `catalog tags` JSON on stdin.
snapshot_id_from_json() { jq -r '[.. | objects | .snapshotId? | select(type == "number")] | max // empty'; }

# table_snapshot TABLE: newest snapshot id that touched DEMO_SCHEMA.TABLE.
table_snapshot() {
  local out id
  out="$(mgmt --json catalog snapshots "$DEMO_TENANT" "$DEMO_DB" --table "$DEMO_SCHEMA.$1" --limit 5)" \
    || { echo "cannot list snapshots of $1" >&2; return 1; }
  id="$(snapshot_id_from_json <<<"$out")"
  [[ "$id" =~ ^[0-9]+$ ]] || { echo "no snapshot id for $1 in: $out" >&2; return 1; }
  printf '%s' "$id"
}

# d1_fingerprint: row counts of three demo tables, to prove D1 never touches the demo data.
d1_fingerprint() {
  local fp
  fp="$(sql_scalar "SELECT concat_ws('/', (SELECT count(*) FROM $DEMO_SCHEMA.region), (SELECT count(*) FROM $DEMO_SCHEMA.nation), (SELECT count(*) FROM $DEMO_SCHEMA.customer))")" || return 1
  [[ "$fp" =~ ^[1-9][0-9]*/[1-9][0-9]*/[1-9][0-9]*$ ]] || { echo "demo tables look empty or unreadable: '$fp'" >&2; return 1; }
  printf '%s' "$fp"
}

# Globals (not locals): the EXIT trap below reads them.
D1_TAG=""
d1_cleanup() {
  local rc=0
  sql_admin "DROP TABLE IF EXISTS $DEMO_SCHEMA.smoke_tt" >/dev/null 2>&1 \
    || { echo "cleanup: could not drop $DEMO_SCHEMA.smoke_tt"; rc=1; }
  if [ -n "$D1_TAG" ]; then
    mgmt tag delete --tenant "$DEMO_TENANT" --db "$DEMO_DB" --name "$D1_TAG" >/dev/null 2>&1 \
      || { echo "cleanup: could not delete tag $D1_TAG"; rc=1; }
  fi
  return $rc
}

d1_time_travel() {
  local t="$DEMO_SCHEMA.smoke_tt" s1 n fp0 fp1 tag out
  trap 'd1_cleanup || exit 1' EXIT
  fp0="$(d1_fingerprint)" || return 1
  sql_admin "CREATE OR REPLACE TABLE $t AS SELECT range AS id FROM range(100)" >/dev/null || { echo "create $t failed"; return 1; }
  s1="$(table_snapshot smoke_tt)" || return 1
  tag="smoke-tt-$(date +%s)"
  mgmt tag create --tenant "$DEMO_TENANT" --db "$DEMO_DB" --name "$tag" --snapshot-id "$s1" >/dev/null \
    || { echo "tag create failed"; return 1; }
  D1_TAG="$tag"
  out="$(mgmt --json catalog tags "$DEMO_TENANT" "$DEMO_DB")" || { echo "cannot list tags"; return 1; }
  jq -e --arg t "$tag" --argjson s "$s1" '[.. | objects | select(.name? == $t and .snapshotId? == $s)] | length == 1' \
    <<<"$out" >/dev/null || { echo "tag $tag does not point at snapshot $s1"; return 1; }

  sql_admin "DELETE FROM $t WHERE id < 50" >/dev/null || { echo "delete failed"; return 1; }
  n="$(sql_scalar "SELECT count(*) FROM $t")" || return 1
  [ "$n" = 50 ] || { echo "after delete the table has $n rows, expected 50"; return 1; }
  n="$(sql_scalar "SELECT count(*) FROM $t AT (VERSION => $s1)")" || return 1
  [ "$n" = 100 ] || { echo "time travel to snapshot $s1 saw $n rows, expected 100"; return 1; }

  sql_admin "DROP TABLE $t" >/dev/null || { echo "drop failed"; return 1; }
  if sql_admin "SELECT count(*) FROM $t" >/dev/null 2>&1; then echo "$t is still readable after DROP"; return 1; fi
  mgmt catalog undrop --tenant "$DEMO_TENANT" --db "$DEMO_DB" --schema "$DEMO_SCHEMA" --table smoke_tt >/dev/null \
    || { echo "undrop failed"; return 1; }
  n="$(sql_scalar "SELECT count(*) FROM $t")" || return 1
  [ "$n" = 50 ] || { echo "undrop brought back $n rows, expected the 50 live before the drop"; return 1; }

  out="$(mgmt --json catalog restore --tenant "$DEMO_TENANT" --db "$DEMO_DB" --schema "$DEMO_SCHEMA" --table smoke_tt --to "$tag" --dry-run)" \
    || { echo "restore dry run failed"; return 1; }
  jq -e --argjson s "$s1" '.dryRun == true and .toSnapshot == $s' <<<"$out" >/dev/null \
    || { echo "restore dry run did not resolve tag $tag to snapshot $s1: $out"; return 1; }
  n="$(sql_scalar "SELECT count(*) FROM $t")" || return 1
  [ "$n" = 50 ] || { echo "the dry run changed the table ($n rows)"; return 1; }
  out="$(mgmt --json catalog restore --tenant "$DEMO_TENANT" --db "$DEMO_DB" --schema "$DEMO_SCHEMA" --table smoke_tt --to "$tag" --yes)" \
    || { echo "restore failed"; return 1; }
  jq -e '.dryRun == false' <<<"$out" >/dev/null || { echo "restore did not report a committed write: $out"; return 1; }
  n="$(sql_scalar "SELECT count(*) FROM $t")" || return 1
  [ "$n" = 100 ] || { echo "restore to tag gave $n rows, expected 100"; return 1; }

  fp1="$(d1_fingerprint)" || return 1
  [ "$fp0" = "$fp1" ] || { echo "demo data changed during D1: $fp0 -> $fp1"; return 1; }
  echo "INFO D1 tag $tag at snapshot $s1; demo tables unchanged ($fp1)"
}

# managed_stats PREFIX: "<objects> <bytes>" under PREFIX of the managed bucket, listed on the host.
managed_stats() {
  local out
  [[ "$1" =~ ^[A-Za-z0-9_.-]+/$ ]] || { echo "unsafe prefix '$1'" >&2; return 1; }
  out="$(host_script "'$1'" <<'EOF2'
set -euo pipefail
. /opt/qod-deploy/lib/common.sh
load_env_file /etc/qod/qod.env
aws_as QOD_MANAGED_STORE_ACCESS_KEY_ID QOD_MANAGED_STORE_SECRET_ACCESS_KEY \
  "$QOD_MANAGED_STORE_ENDPOINT" s3api list-objects-v2 --bucket "$QOD_MANAGED_STORE_BUCKET" \
  --prefix "$1" --query 'Contents[].Size' --output text \
  | tr '\t' '\n' | awk '/^[0-9]+$/ { n++; b += $1 } END { print "STATS", n + 0, b + 0 }'
EOF2
)" || return 1
  stats_from_output <<<"$out"
}

# stats_from_output: "<objects> <bytes>" from the STATS line on stdin; fails when absent.
stats_from_output() {
  local l
  l="$(sed -n 's/^STATS \([0-9][0-9]*\) \([0-9][0-9]*\)$/\1 \2/p' | tail -1)"
  [ -n "$l" ] || return 1
  printf '%s' "$l"
}

# d2_verdict STATUS OBJ_BEFORE BYTES_BEFORE OBJ_AFTER BYTES_AFTER FILES_CLEANED BYTES_RECLAIMED ERROR
# Prints the reason. Exit 0 = reclaimed in the bucket, 1 = failure, 77 = nothing was eligible (SKIP).
d2_verdict() {
  if [ "$1" != succeeded ]; then echo "maintenance run ended '$1': ${8:-no error text}"; return 1; fi
  if [ "$4" -lt "$2" ] || [ "$5" -lt "$3" ]; then
    echo "INFO managed prefix shrank: $2 objs/$3 B -> $4 objs/$5 B"
    return 0
  fi
  if [ "$6" -gt 0 ] || [ "$7" -gt 0 ]; then
    echo "run reports cleaned files ($6) / reclaimed bytes ($7) but the prefix is unchanged ($4 objs/$5 B): the silent no-op risk (spec section 10)"
    return 1
  fi
  echo "run succeeded but nothing was eligible: v0.9.11 refuses retention, cleanup grace and orphan age below 1 day (MaintenanceHandlers.scala:78-85), so data younger than a day is never reclaimed. Re-run D2 24h later (the churn left by this run is then eligible)"
  return 77
}

D2_TABLE_DROP=smoke_maint
d2_cleanup() {
  sql_admin "DROP TABLE IF EXISTS $DEMO_SCHEMA.$D2_TABLE_DROP" >/dev/null 2>&1 \
    || { echo "cleanup: could not drop $DEMO_SCHEMA.$D2_TABLE_DROP"; return 1; }
}

# d2_poll_run RUN_ID: prints the run entry JSON once it is terminal; fails on timeout.
d2_poll_run() {
  local deadline entry status
  deadline=$(( $(date +%s) + ${D2_TIMEOUT:-900} ))
  while :; do
    entry="$(mgmt --json maintenance runs --tenant "$DEMO_TENANT" --db "$DEMO_DB" --limit 20 2>/dev/null \
      | jq -c --argjson id "$1" '[.. | objects | select(.id? == $id)] | .[0] // empty' 2>/dev/null || true)"
    if [ -n "$entry" ]; then
      status="$(jq -r '.status' <<<"$entry")"
      case "$status" in succeeded|failed|partial) printf '%s' "$entry"; return 0 ;; esac
    fi
    [ "$(date +%s)" -le "$deadline" ] || return 1
    sleep "${WAIT_STEP:-5}"
  done
}

# D2 measures the managed prefix of demo_tpch only (never the whole bucket) and does not touch the
# maintenance policy: a manual run uses the effective policy as it is, and the API cannot lower it
# below the 1 day minimum anyway, so there is nothing to restore.
d2_maintenance() {
  local t="$DEMO_SCHEMA.$D2_TABLE_DROP" prefix i ob sb oa sa resp run_id entry status fc br err
  trap 'd2_cleanup || exit 1' EXIT
  prefix="$(managed_prefix_of "$DEMO_DB")" || return 1
  [[ "$prefix" =~ ^[A-Za-z0-9_.-]+/$ ]] || { echo "unexpected data path prefix '$prefix' for $DEMO_DB"; return 1; }
  sql_admin "CREATE OR REPLACE TABLE $t AS SELECT range AS id, 'x' || range AS p FROM range(200000)" >/dev/null \
    || { echo "create $t failed"; return 1; }
  for i in 1 2 3; do
    sql_admin "DELETE FROM $t WHERE id % 2 = $((i % 2))" >/dev/null || { echo "churn delete $i failed"; return 1; }
    sql_admin "INSERT INTO $t SELECT range, 'y' || range FROM range(20000)" >/dev/null || { echo "churn insert $i failed"; return 1; }
  done
  sql_admin "DROP TABLE $t" >/dev/null || { echo "drop of $t failed"; return 1; }
  read -r ob sb <<<"$(managed_stats "$prefix")" || true
  [[ "${ob:-}" =~ ^[0-9]+$ && "${sb:-}" =~ ^[0-9]+$ ]] || { echo "cannot list $prefix before the run"; return 1; }
  resp="$(mgmt --json maintenance run --tenant "$DEMO_TENANT" --db "$DEMO_DB")" || { echo "maintenance run was refused"; return 1; }
  run_id="$(jq -r '.id // empty' <<<"$resp")"
  [[ "$run_id" =~ ^[0-9]+$ ]] || { echo "no run id in: $resp"; return 1; }
  entry="$(d2_poll_run "$run_id")" || { echo "maintenance run $run_id did not finish within ${D2_TIMEOUT:-900}s"; return 1; }
  sleep "${D2_SETTLE:-5}"
  read -r oa sa <<<"$(managed_stats "$prefix")" || true
  [[ "${oa:-}" =~ ^[0-9]+$ && "${sa:-}" =~ ^[0-9]+$ ]] || { echo "cannot list $prefix after the run"; return 1; }
  status="$(jq -r '.status' <<<"$entry")"
  fc="$(jq -r '.filesCleaned // 0' <<<"$entry")"
  br="$(jq -r '.bytesReclaimed // 0' <<<"$entry")"
  err="$(jq -r '.error // ""' <<<"$entry")"
  echo "INFO run $run_id $status, filesCleaned=$fc orphansDeleted=$(jq -r '.orphansDeleted // 0' <<<"$entry") bytesReclaimed=$br"
  echo "INFO managed prefix $prefix: $ob objs/$sb B -> $oa objs/$sa B"
  d2_verdict "$status" "$ob" "$sb" "$oa" "$sa" "$fc" "$br" "$err"
}

group_data() {
  if selected D1; then check D1 "time travel, tag, undrop and table restore on smoke_tt" d1_time_travel; fi
  if selected D2; then check D2 "maintenance run on the managed prefix reclaims old files" d2_maintenance; fi
}
