#!/usr/bin/env bash
# Section 9, "Install and lifecycle". L1 (fresh install) is proven by Task 16's
# run log, not here. L2 idempotency, L3 restart and reboot, L4 node respawn.

# pool_serving: the demo pool answers and TPC-H nation holds its 25 rows.
pool_serving() {
  local out n
  out="$(sql_admin "SELECT count(*) FROM $DEMO_SCHEMA.nation" 2>&1)" || return 1
  n="$(first_int <<<"$out")"
  [ "$n" = 25 ]
}

l2_idempotent() {
  local out
  out="$(host "cd /opt/qod-deploy-src/ovhcloud/baremetal && sudo ./install.sh 2>&1")" \
    || { echo "install.sh failed on re-run: $(tail -3 <<<"$out")"; return 1; }
  tail -1 <<<"$out" | grep -q '^install.sh: done, changed: 0$' \
    || { echo "install.sh changed something on re-run: $(tail -1 <<<"$out")"; return 1; }
  # Real change markers of provision-demo.sh: "created: ..." (qod_ensure, user
  # creation) and "[qod] changed: ..." (TPC-H load, init-sql update). Output
  # "exists: ..." is the no-op form. RBAC statements are re-applied each run by
  # design and print nothing when they execute, so they are not a change marker.
  out="$(host "sudo /opt/qod-deploy/provision-demo.sh 2>&1")" \
    || { echo "provision-demo.sh failed on re-run: $(tail -3 <<<"$out")"; return 1; }
  if grep -qE '^created:|^\[qod\] changed:' <<<"$out"; then
    echo "provision-demo.sh created or changed something on re-run:"
    grep -E '^created:|^\[qod\] changed:' <<<"$out"
    return 1
  fi
  grep -q '^\[qod\] provision-demo: done$' <<<"$out" \
    || { echo "provision-demo.sh did not reach its done line"; return 1; }
}

l3_restart() {
  host sudo systemctl restart qod-manager || { echo "systemctl restart failed"; return 1; }
  wait_until 600 pool_serving || { echo "pool not serving 600s after restart"; return 1; }
}

l3_reboot() {
  host sudo systemctl reboot || true   # ssh drops while the host goes down
  sleep 60
  wait_until 900 host true || { echo "host not back after 900s"; return 1; }
  open_tunnel || { echo "cannot reopen the tunnel"; return 1; }
  wait_until 900 pool_serving || { echo "pool not serving 900s after reboot"; return 1; }
}

node_count() { host "pgrep -u qod -x $NODE_PROCESS | wc -l" | tr -d ' '; }

# node_replaced PID BEFORE: old pid gone (positively reported by the host) and
# the node count is back to what it was.
node_replaced() {
  local state n
  state="$(host "if sudo kill -0 $1 2>/dev/null; then echo alive; else echo gone; fi")" || return 1
  [ "$state" = gone ] || return 1
  n="$(node_count)" || return 1
  [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge "$2" ]
}

l4_respawn() {
  local pid before
  before="$(node_count)" || { echo "cannot count nodes"; return 1; }
  [[ "$before" =~ ^[0-9]+$ ]] && [ "$before" -ge 1 ] || { echo "no $NODE_PROCESS node process found"; return 1; }
  pid="$(host "pgrep -u qod -x $NODE_PROCESS | head -1")" || return 1
  [[ "$pid" =~ ^[0-9]+$ ]] || { echo "bad pid '$pid'"; return 1; }
  host sudo kill -9 "$pid" || { echo "kill -9 $pid failed"; return 1; }
  # reconcile interval is 30s (QOD_RECONCILE_INTERVAL_SEC, application.conf:144); allow 3 intervals
  wait_until 90 node_replaced "$pid" "$before" || { echo "node not respawned within 90s"; return 1; }
  wait_until 120 pool_serving || { echo "pool not serving 120s after respawn"; return 1; }
}

group_lifecycle() {
  if selected L2; then check L2 "re-running install.sh and provision-demo.sh is a no-op" l2_idempotent; fi
  if selected L3 disruptive; then
    check L3a "systemctl restart qod-manager brings pools back" l3_restart
    check L3b "host reboot brings pools back, data intact" l3_reboot
  fi
  if selected L4 disruptive; then
    if [ "$(node_count 2>/dev/null)" = 0 ]; then
      skip L4 "killed Quack node is respawned" "no process named $NODE_PROCESS owned by qod; set NODE_PROCESS (PHASE0.md Q3)"
    else
      check L4 "killed Quack node is respawned within the reconcile interval" l4_respawn
    fi
  fi
}
