#!/usr/bin/env bash
# End-to-end acceptance test for the OVHcloud single-node QoD deployment.
# Run from the operator workstation, after `terraform apply` in ../terraform.
#
#   QOD_SMOKE_ADMIN_PASSWORD=... ./smoke.sh [--only AC1,AC2,...]
#
# Each ACn function maps 1:1 to the acceptance criteria in specs/ovh-specs.md.
set -euo pipefail

TF_DIR="${TF_DIR:-$(cd "$(dirname "$0")/../terraform" && pwd)}"
SSH_USER="${SSH_USER:-ubuntu}"
ONLY=""
[ "${1:-}" = "--only" ] && ONLY="${2:?usage: smoke.sh [--only AC1,AC2,...]}"

need() { command -v "$1" >/dev/null || { echo "missing prerequisite: $1" >&2; exit 2; }; }
need terraform; need ssh; need uvx; need nc
: "${QOD_SMOKE_ADMIN_PASSWORD:?set QOD_SMOKE_ADMIN_PASSWORD (the terraform admin_password)}"

tfout() { terraform -chdir="$TF_DIR" output -raw "$1"; }

IP="$(tfout manager_public_ip)"
PG_HOST="$(tfout pg_host)"
PG_PORT="$(tfout pg_port)"
BUCKET="$(tfout ducklake_bucket)"
S3_ENDPOINT="$(tfout s3_endpoint)"
QOD_VER="$(ssh "$SSH_USER@$IP" "sudo grep '^QOD_VERSION=' /etc/quack-on-demand.env | cut -d= -f2")"
API_KEY="$(ssh "$SSH_USER@$IP" "sudo grep '^QOD_API_KEY=' /etc/quack-on-demand.env | cut -d= -f2")"

QOD="uvx qod@$QOD_VER"
TENANT=smoke
DB=lake
POOL=bi

# All CLI/REST management traffic goes through an SSH tunnel: the REST port
# is not public (SR-3) and the smoke test proves that posture works.
TUNNEL_PORT=20900
open_tunnel() {
  pkill -f "ssh -f -N .*$TUNNEL_PORT:localhost:20900" 2>/dev/null || true
  ssh -f -N -o ExitOnForwardFailure=yes -L "$TUNNEL_PORT:localhost:20900" "$SSH_USER@$IP"
  trap 'pkill -f "ssh -f -N .*$TUNNEL_PORT:localhost:20900" || true' EXIT
}

mgmt_env() {
  env QOD_MANAGER_URL="http://localhost:$TUNNEL_PORT" QOD_API_KEY="$API_KEY" "$@"
}

sql_env() {
  env QOD_HOST="$IP" QOD_PORT=31338 QOD_TLS=true QOD_TLS_VERIFY=false \
      QOD_TENANT="$TENANT" QOD_POOL="$POOL" \
      QOD_USER=admin QOD_PASSWORD="$QOD_SMOKE_ADMIN_PASSWORD" QOD_SUPERUSER=true "$@"
}

# shellcheck disable=SC2086 # $QOD is deliberately split into "uvx qod@VERSION" as two argv words
run_sql() { sql_env $QOD sql "$1"; }

bucket_stats() {
  # prints "<object_count> <total_bytes>"
  AWS_ACCESS_KEY_ID="$(ssh "$SSH_USER@$IP" "sudo grep '^QOD_S3_ACCESS_KEY_ID=' /etc/quack-on-demand.env | cut -d= -f2")" \
  AWS_SECRET_ACCESS_KEY="$(ssh "$SSH_USER@$IP" "sudo grep '^QOD_S3_SECRET_ACCESS_KEY=' /etc/quack-on-demand.env | cut -d= -f2")" \
  aws s3 ls "s3://$BUCKET" --recursive --summarize --endpoint-url "$S3_ENDPOINT" \
    | awk '/Total Objects:/{o=$3} /Total Size:/{s=$3} END{print o, s}'
}

wait_for_service() {
  # Each stage gets its own deadline computed from the same total budget: a
  # slow systemd stage must not eat into the REST stage's time and produce a
  # misleading "REST not answering" error. Callers pass generous totals, so
  # granting the full budget again for stage 2 is fine.
  local budget="$1"
  local deadline=$(( $(date +%s) + budget ))
  until ssh "$SSH_USER@$IP" "systemctl is-active --quiet quack-on-demand"; do
    [ "$(date +%s)" -gt "$deadline" ] && { echo "service not active in time" >&2; return 1; }
    sleep 10
  done
  deadline=$(( $(date +%s) + budget ))
  # shellcheck disable=SC2086 # $QOD is deliberately split into "uvx qod@VERSION" as two argv words
  until mgmt_env curl -fsS "http://localhost:$TUNNEL_PORT/api/health" >/dev/null 2>&1 \
     || mgmt_env $QOD status >/dev/null 2>&1; do
    [ "$(date +%s)" -gt "$deadline" ] && { echo "REST not answering in time" >&2; return 1; }
    sleep 10
  done
}

ac1() { # under-30-minutes zero-to-running (measures the post-apply half)
  echo "== AC-1: service reaches active + REST answers"
  wait_for_service 900 || return 1
  echo "AC-1 OK"
}

ac2() { # TLS FlightSQL query over object-storage-backed table
  echo "== AC-2: tenant/pool + TLS query returning object-storage rows"
  # shellcheck disable=SC2086 # $QOD is deliberately split into "uvx qod@VERSION" as two argv words
  mgmt_env $QOD tenant create "$TENANT" || true
  # shellcheck disable=SC2086 # $QOD is deliberately split into "uvx qod@VERSION" as two argv words
  mgmt_env $QOD database create --tenant "$TENANT" --name "$DB" \
    --kind ducklake --data-path "s3://$BUCKET/${TENANT}_${DB}" || true
  # shellcheck disable=SC2086 # $QOD is deliberately split into "uvx qod@VERSION" as two argv words
  mgmt_env $QOD pool create --tenant "$TENANT" --db "$DB" --pool "$POOL" --size 1 --dual 1 || true
  sleep 15
  run_sql "CREATE TABLE IF NOT EXISTS smoke_t AS SELECT range AS id, 'x' || range AS payload FROM range(100000);"
  ROWS="$(run_sql "SELECT count(*) AS n FROM smoke_t;" | grep -o '[0-9]\+' | head -1)"
  [ "$ROWS" = "100000" ] || { echo "expected 100000 rows, got $ROWS" >&2; return 1; }
  read -r OBJ _ <<<"$(bucket_stats)"
  [ "$OBJ" -gt 0 ] || { echo "no objects in bucket: table is not object-storage backed" >&2; return 1; }
  echo "AC-2 OK ($ROWS rows, $OBJ objects in bucket)"
}

ac3() { # node holds no durable state: replace the VM, data survives
  echo "== AC-3: instance replacement preserves data"
  terraform -chdir="$TF_DIR" apply -auto-approve \
    -replace=module.instance.openstack_compute_instance_v2.qod \
    || { echo "instance replacement apply failed" >&2; return 1; }
  IP="$(tfout manager_public_ip)"   # the public IP changes on replacement
  open_tunnel                        # re-point the management tunnel at it
  wait_for_service 900
  ROWS="$(run_sql "SELECT count(*) AS n FROM smoke_t;" | grep -o '[0-9]\+' | head -1)"
  [ "$ROWS" = "100000" ] || { echo "data lost across replacement" >&2; return 1; }
  echo "AC-3 OK"
}

ac4() { # kill -> auto-restart -> query success within 60s
  echo "== AC-4: crash recovery under 60s"
  ssh "$SSH_USER@$IP" "sudo pkill -f quack-on-demand-assembly" \
    || { echo "failed to kill the manager process over ssh" >&2; return 1; }
  T0="$(date +%s)"
  until run_sql "SELECT 1;" >/dev/null 2>&1; do
    ELAPSED=$(( $(date +%s) - T0 ))
    [ "$ELAPSED" -gt 60 ] && { echo "no successful query within 60s (${ELAPSED}s)" >&2; return 1; }
    sleep 3
  done
  echo "AC-4 OK ($(( $(date +%s) - T0 ))s)"
}

# Restore the pre-AC-5 env file and restart. Called on every ac5 exit path
# (pass or fail) so a failed check never leaves the box on the bad config.
ac5_restore() {
  ssh "$SSH_USER@$IP" "sudo mv /etc/quack-on-demand.env.bak /etc/quack-on-demand.env && sudo systemctl restart quack-on-demand"
}

ac5() { # default credentials refused at startup
  echo "== AC-5: default admin password refused"
  ssh "$SSH_USER@$IP" "sudo sed -i.bak 's/^QOD_ADMIN_PASSWORD=.*/QOD_ADMIN_PASSWORD=admin/' /etc/quack-on-demand.env && sudo systemctl restart quack-on-demand" || true
  sleep 5
  if ssh "$SSH_USER@$IP" "systemctl is-active --quiet quack-on-demand"; then
    echo "service started with default credentials: SR-1 violated" >&2
    ac5_restore
    return 1
  fi
  if ! ssh "$SSH_USER@$IP" "sudo journalctl -u quack-on-demand -n 20 --no-pager | grep -q 'PREFLIGHT REFUSED'"; then
    echo "no clear preflight error in journal" >&2
    ac5_restore
    return 1
  fi
  ac5_restore
  wait_for_service 300 || { echo "service did not recover after credential restore" >&2; return 1; }
  echo "AC-5 OK"
}

ac6() { # database unreachable from outside the private network
  echo "== AC-6: managed PostgreSQL not reachable from the internet"
  if nc -z -w 5 "$PG_HOST" "$PG_PORT" 2>/dev/null; then
    echo "database port open from the internet" >&2; return 1
  fi
  echo "AC-6 OK"
}

ac7() { # maintenance reclaims space, asserted not assumed (OQ-4)
  echo "== AC-7: maintenance cycle observably reclaims files"
  need aws
  # churn: rewrite the table several times to strand old parquet + snapshots
  for i in 1 2 3; do
    run_sql "DELETE FROM smoke_t WHERE id % 2 = $((i % 2));"
    run_sql "INSERT INTO smoke_t SELECT range, 'y' || range FROM range(10000);"
  done
  read -r OBJ_BEFORE SIZE_BEFORE <<<"$(bucket_stats)"
  # shellcheck disable=SC2086 # $QOD is deliberately split into "uvx qod@VERSION" as two argv words
  mgmt_env $QOD maintenance policy-upsert --tenant "$TENANT" --db "$DB" \
    --scope-kind tenantdb --enabled --retention-days 0 \
    --compaction-enabled --cleanup-grace-days 0 --orphan-min-age-days 0
  # shellcheck disable=SC2086 # $QOD is deliberately split into "uvx qod@VERSION" as two argv words
  mgmt_env $QOD maintenance run --tenant "$TENANT" --db "$DB"
  sleep 120
  # shellcheck disable=SC2086 # $QOD is deliberately split into "uvx qod@VERSION" as two argv words
  mgmt_env $QOD maintenance runs --tenant "$TENANT" --db "$DB" --limit 5
  read -r OBJ_AFTER SIZE_AFTER <<<"$(bucket_stats)"
  echo "bucket: $OBJ_BEFORE objs/$SIZE_BEFORE B -> $OBJ_AFTER objs/$SIZE_AFTER B"
  if [ "$OBJ_AFTER" -ge "$OBJ_BEFORE" ] && [ "$SIZE_AFTER" -ge "$SIZE_BEFORE" ]; then
    echo "OQ-4 ALERT: maintenance ran but reclaimed nothing; do not trust cleanup" >&2
    return 1
  fi
  echo "AC-7 OK"
}

ac8() { # no secret in outputs; env file locked down; metadata blocked
  echo "== AC-8: secret hygiene"
  OUT_JSON="$(terraform -chdir="$TF_DIR" output -json)" \
    || { echo "terraform output -json failed" >&2; return 1; }
  for needle in "$QOD_SMOKE_ADMIN_PASSWORD" "$API_KEY"; do
    if grep -qF "$needle" <<<"$OUT_JSON"; then
      echo "secret value present in terraform outputs" >&2; return 1
    fi
  done
  PERMS="$(ssh "$SSH_USER@$IP" "stat -c '%a %U' /etc/quack-on-demand.env")"
  [ "$PERMS" = "600 root" ] || { echo "env file is $PERMS, want 600 root" >&2; return 1; }
  if ssh "$SSH_USER@$IP" "sudo -u nobody curl -s --max-time 5 http://169.254.169.254/openstack/latest/user_data" | grep -q QOD_ADMIN_PASSWORD; then
    echo "metadata user_data readable by non-root" >&2; return 1
  fi
  echo "AC-8 OK"
}

open_tunnel
FAILED=0
for ac in ac1 ac2 ac3 ac4 ac5 ac6 ac7 ac8; do
  if [ -n "$ONLY" ] && ! grep -qi "${ac/ac/AC}" <<<"$ONLY"; then continue; fi
  "$ac" || { echo "** ${ac^^} FAILED"; FAILED=1; }
done
exit "$FAILED"
