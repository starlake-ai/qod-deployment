#!/usr/bin/env bash
# compute_sizing MEM_GIB CPUS [NODE_MEM_GIB]: per-node DuckDB budgets for a
# pool of dual nodes on one host (deploy-single-server guide, sections 2.2, 3).
compute_sizing() {
  local mem="$1" cpus="$2" node_mem="${3:-16}"
  local headroom=$(( mem / 10 )); [ "$headroom" -lt 4 ] && headroom=4
  local usable=$(( mem - 2 - headroom ))
  [ "$usable" -ge 4 ] || { echo "host too small: ${usable} GiB usable for nodes" >&2; return 1; }
  if [ "$usable" -lt "$node_mem" ]; then node_mem=$(( usable / 4 * 4 )); [ "$node_mem" -lt 4 ] && node_mem=4; fi
  local threads=$(( node_mem / 4 ))
  local by_mem=$(( usable / node_mem ))
  local by_cpu=$(( (cpus - 2) / threads ))
  local nodes=$by_mem
  [ "$by_cpu" -lt "$nodes" ] && nodes=$by_cpu
  [ "$nodes" -gt 8 ] && nodes=8
  [ "$nodes" -lt 1 ] && nodes=1
  echo "NODES=$nodes THREADS=$threads MEMORY_LIMIT_GIB=$(( node_mem * 8 / 10 ))"
}
