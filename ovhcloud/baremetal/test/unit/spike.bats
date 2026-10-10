load helpers
setup() {
  setup_common
  export ENV_FILE="$TMP/qod.env" PHASE0_OUT="$TMP/PHASE0.md" PHASE0_ENV="$TMP/run/qod-phase0.env"
  mkdir -p "$TMP/run"
  cp "$BM/test/fixtures/qod.env.valid" "$ENV_FILE"
  : >"$PHASE0_OUT"
  SPIKE_SOURCE_ONLY=1 . "$BM/phase0/spike.sh"
  set +u
  stub curl 0; stub qod 0; stub systemctl 0; stub psql 0
}
teardown() { trap - EXIT; teardown_common; }

@test "transient manager env copy replaces the control plane database, mode 600" {
  write_phase0_env
  [ "$(grep -c '^QOD_PG_DBNAME=' "$PHASE0_ENV")" -eq 1 ]
  grep -qx 'QOD_PG_DBNAME=qod_phase0' "$PHASE0_ENV"
  [ "$(stat -c %a "$PHASE0_ENV")" = 600 ]
  grep -qx 'QOD_PG_HOST=postgresql-abc123.database.cloud.ovh.net' "$PHASE0_ENV"
  # the production env file is untouched
  grep -qx 'QOD_PG_DBNAME=qod' "$ENV_FILE"
}

@test "q3 teardown deletes pool, tenant-db by full name with purge, tenant, then the transient control plane" {
  write_phase0_env
  QOD_Q3_STARTED=1
  q3_teardown
  [ "$QOD_Q3_STARTED" = 0 ]
  grep -n . "$CALLS" >"$TMP/order"
  grep -q "qod pool delete --tenant phase0 --db phase0_lake --pool bi --force" "$CALLS"
  grep -q "qod database delete --tenant phase0 --name phase0_lake --purge-managed-data" "$CALLS"
  grep -q "qod tenant delete phase0" "$CALLS"
  grep -q "systemctl stop qod-phase0" "$CALLS"
  grep -q "DROP DATABASE IF EXISTS qod_phase0 WITH (FORCE)" "$CALLS"
  # order: API deletes, then stop, then drop
  line() { grep -n -- "$1" "$CALLS" | head -1 | cut -d: -f1; }
  [ "$(line 'pool delete')" -lt "$(line 'database delete')" ]
  [ "$(line 'database delete')" -lt "$(line 'tenant delete')" ]
  [ "$(line 'tenant delete')" -lt "$(line 'systemctl stop qod-phase0')" ]
  [ "$(line 'systemctl stop qod-phase0')" -lt "$(line 'DROP DATABASE IF EXISTS qod_phase0')" ]
  [ ! -e "$PHASE0_ENV" ]
  grep -q "teardown: tenant delete" "$PHASE0_OUT"
  ! grep -q "$QOD_PG_PASSWORD" "$CALLS" "$PHASE0_OUT"
  ! grep -q "dbname=qod " "$CALLS"
}

@test "q3 teardown never drops the production control plane database" {
  QOD_Q3_STARTED=1
  q3_teardown
  ! grep -qE "DROP DATABASE[^;]*\"?qod\"?( |$)" "$CALLS"
  ! grep -q "DROP DATABASE IF EXISTS qod " "$CALLS"
}

@test "q6 looks for the transient control plane, not the production one" {
  grep -q "datname IN ('\$PHASE0_CP_DB','phase0_lake')" "$BM/phase0/spike.sh"
  ! grep -q "IN ('qod'," "$BM/phase0/spike.sh"
}
