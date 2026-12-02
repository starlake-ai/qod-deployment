#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# End-to-end check of terraform/onprem/kubernetes on a throwaway k3d cluster:
# creates the k3d cluster qod-smoke with its own kubeconfig, runs
# smoke-cluster.sh against it with the k3s inputs, then deletes the cluster.
# Needs docker and k3d, plus what smoke-cluster.sh needs (kubectl, terraform,
# duckdb, qod, openssl, curl, perl).
# Usage: terraform/onprem/kubernetes/tests/smoke-k3d.sh
#   DUCKDB=/path/to/duckdb picks the DuckDB CLI (default: duckdb on PATH).
#   KEEP=1 keeps the cluster and the stack; both scripts print how to clean up.
#
# Neither script reads or writes Terraform files in this checkout, nor your
# ~/.kube/config: the kubeconfig lives in a temporary directory.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
CLUSTER=qod-smoke
K3D_WORK="$(mktemp -d)"
# k3d adds every cluster it creates to the default kubeconfig, $KUBECONFIG
# or else ~/.kube/config, and removes it on delete: point it at our own file.
export KUBECONFIG="$K3D_WORK/kubeconfig"
step() { printf '\n==> %s\n' "$*"; }

cleanup() {
  local status=$?
  set +e
  if [ "${KEEP:-0}" = 1 ]; then
    echo "KEEP=1: k3d cluster $CLUSTER kept (KUBECONFIG=$K3D_WORK/kubeconfig)"
    echo "  clean up after the stack: KUBECONFIG=$KUBECONFIG k3d cluster delete $CLUSTER; rm -rf $K3D_WORK"
    exit "$status"
  fi
  step "delete the k3d cluster $CLUSTER"
  k3d cluster delete "$CLUSTER" >/dev/null 2>&1 || echo "WARN: k3d cluster delete $CLUSTER failed"
  rm -rf "$K3D_WORK"
  exit "$status"
}
trap cleanup EXIT

step "k3d cluster $CLUSTER with ports 31338 and 9494 on the host"
k3d cluster create "$CLUSTER" --agents 1 --wait \
  --kubeconfig-update-default=false --kubeconfig-switch-context=false \
  -p "31338:31338@loadbalancer" -p "9494:9494@loadbalancer" >/dev/null
k3d kubeconfig get "$CLUSTER" > "$KUBECONFIG"

# k3s defaults; sizes and request defaults come from smoke-cluster.sh. The
# annotation means nothing to ServiceLB: smoke-cluster.sh checks that it
# reaches the client Service.
cat > "$K3D_WORK/k3s.tfvars" <<'EOF'
distribution   = "k3s"
lb_annotations = { "qod.starlake.ai/smoke" = "k3d" }
EOF

# The host reaches ServiceLB through k3d's port mapping on 127.0.0.1, and the
# traffic arrives from the k3d network: allow that subnet.
CLIENT_CIDR="$(docker network inspect "k3d-$CLUSTER" -f '{{(index .IPAM.Config 0).Subnet}}')" \
  TFVARS_EXTRA="$K3D_WORK/k3s.tfvars" \
  LB_HOST=127.0.0.1 \
  "$HERE/smoke-cluster.sh"
