#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# End-to-end check of terraform/onprem/kubernetes on an existing cluster (k3s,
# AKS, EKS, GKE, OVH MKS...): TLS clients through the load balancer, metrics
# and logs, the telemetry NetworkPolicies, manager failover, the allow-list
# and a clean destroy. It never deletes the cluster.
#
# Needs kubectl, terraform, duckdb, qod (uvx qod), openssl, curl, perl.
#
# Inputs (environment):
#   KUBECONFIG    required. A kubeconfig file for the target cluster; its
#                 current context is used. Refused when unset, when it lists
#                 several files, or when it is your ~/.kube/config.
#   CLIENT_CIDR   required. The range this machine's traffic comes from as the
#                 load balancer sees it: on a cloud, your public IP as /32
#                 (example 203.0.113.7/32). Becomes flightsql_allowed_cidrs.
#   TFVARS_EXTRA  optional. A tfvars file layered over the script's defaults:
#                 distribution (required by the stack unless you set it here,
#                 the default is "generic"), storage_class, lb_annotations,
#                 lb_snat_cidrs, postgres_pod_cidrs... It may not set
#                 kubeconfig_path or flightsql_allowed_cidrs, and every key
#                 must be a variable of the stack (Terraform only warns).
#   LB_HOST       optional. Address to reach the client load balancer on
#                 (ports 31338 and 9494). Default: the qod-client Service's
#                 status (IP or hostname).
#   DUCKDB        optional. DuckDB CLI (default: duckdb on PATH).
#   READY_TIMEOUT optional. Bound, in seconds, on every readiness, load
#                 balancer and teardown wait (default 900).
#   KEEP=1        skip teardown; the run prints its work directory and how to
#                 destroy the stack.
#
# The run never reads or writes Terraform files in this checkout: it copies the
# stack and the module into a temporary directory and keeps its state there.
#
# The checks themselves live in terraform/modules/qod-kubernetes/tests/smoke-lib.sh,
# which every Kubernetes stack's smoke test shares.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../../../.." && pwd)"
READY_TIMEOUT="${READY_TIMEOUT:-900}"
export DUCKDB="${DUCKDB:-duckdb}"
STACK_NAMESPACES="qod qod-data qod-telemetry"
# shellcheck source=../../../modules/qod-kubernetes/tests/smoke-lib.sh
. "$REPO/terraform/modules/qod-kubernetes/tests/smoke-lib.sh"

# --- inputs ---------------------------------------------------------------------
smoke_require_kubeconfig
[ -n "${CLIENT_CIDR:-}" ] || fail "set CLIENT_CIDR (your address as the load balancer sees it, for example 203.0.113.7/32)"
EXTRA=""
if [ -n "${TFVARS_EXTRA:-}" ]; then
  [ -f "$TFVARS_EXTRA" ] || fail "TFVARS_EXTRA $TFVARS_EXTRA is not a file"
  EXTRA="$(abspath "$TFVARS_EXTRA")"
  smoke_check_tfvars "$EXTRA" terraform/onprem/kubernetes kubeconfig_path flightsql_allowed_cidrs
fi
smoke_require_fresh_cluster

WORK="$(mktemp -d)"
STACK="$WORK/tree/terraform/onprem/kubernetes"
TF=(terraform -chdir="$STACK")

# Var files, later ones win: the script's defaults, TFVARS_EXTRA, then the
# script's own kubeconfig and allow-list.
cat > "$WORK/defaults.tfvars" <<'EOF'
distribution         = "generic"
query_default_cpu    = "250m"
query_default_memory = "1Gi"
s3_volume_size       = "5Gi"
postgres_volume_size = "2Gi"
EOF
VARFILES=(-var-file="$WORK/defaults.tfvars")
[ -n "$EXTRA" ] && { cp "$EXTRA" "$WORK/extra.tfvars"; VARFILES+=(-var-file="$WORK/extra.tfvars"); }
VARFILES+=(-var-file="$WORK/smoke.tfvars")
write_vars() {
  cat > "$WORK/smoke.tfvars" <<EOF
kubeconfig_path         = "$KUBECONFIG"
flightsql_allowed_cidrs = ["$1"]
EOF
}

# Destroy must succeed and remove every namespace, LoadBalancer Service, PVC
# and PV of the stack; the run fails if it did not. The cluster stays. Bounded:
# the provider gives up on a Service its cloud never releases, and the wait
# for leftovers stops after READY_TIMEOUT. A failed destroy keeps its state.
teardown() {
  local status=$? destroy_ok=1 left="" stuck
  set +e
  stop_forwards
  if [ "${KEEP:-0}" = 1 ]; then
    echo "KEEP=1: the stack stays on $CONTEXT, its state in $WORK"
    echo "  clean up: ${TF[*]} destroy -auto-approve ${VARFILES[*]}; rm -rf $WORK"
    [ "$PASSED" = 1 ] || exit $((status ? status : 1))
    exit "$status"
  fi
  step "teardown"
  if [ -f "$WORK/smoke.tfvars" ]; then
    if ! "${TF[@]}" destroy -auto-approve -input=false "${VARFILES[@]}" >"$WORK/destroy.log" 2>&1; then
      destroy_ok=0
      tail -40 "$WORK/destroy.log"
      # The state still holds what is left: one look is enough.
      left="$(stack_leftovers)"
    else
      # Namespaces, load balancers and disks go after destroy returns.
      smoke_wait_no_leftovers
      left="$LEFT"
    fi
  fi
  stuck="$(tr ' ' '\n' <<<"$left" | sed -n 's#^service/##p')"
  # shellcheck disable=SC2086 # one Service per word
  [ -n "$stuck" ] && explain_stuck_lbs $stuck
  if [ "$destroy_ok" = 0 ]; then
    # Without the state nothing could destroy the rest: keep it.
    echo "FAIL: terraform destroy failed; its state stays in $WORK"
    echo "  after the cleanup above, retry: ${TF[*]} destroy -auto-approve ${VARFILES[*]}; rm -rf $WORK"
    exit 1
  fi
  rm -rf "$WORK"
  if [ -n "$left" ]; then echo "FAIL: left after destroy: $left"; exit 1; fi
  echo "teardown: destroy succeeded; no namespace, LoadBalancer Service, PVC or PV of the stack left"
  # Only a run that reached PASS succeeds: a bash error (a syntax error while
  # the script is edited mid-run) can leave $? at 0 in this trap.
  [ "$PASSED" = 1 ] || exit $((status ? status : 1))
  exit "$status"
}
PASSED=0
trap teardown EXIT

# --- run --------------------------------------------------------------------------

step "copy the stack and the module into $WORK/tree (cluster: $CONTEXT)"
smoke_copy_tree terraform/onprem/kubernetes terraform/modules/qod-kubernetes

step "apply (allowed: $CLIENT_CIDR)"
write_vars "$CLIENT_CIDR"
"${TF[@]}" init -input=false -lockfile=readonly >/dev/null
"${TF[@]}" apply -auto-approve -input=false "${VARFILES[@]}" 2>&1 | tee "$WORK/apply.log"
# A backstop for the key check above.
if grep -q 'undeclared variable' "$WORK/apply.log"; then
  fail "a var file sets a variable the stack does not declare (see the warning above)"
fi

smoke_managers_ready
smoke_api_egress endpoints
smoke_read_credentials
smoke_lb_annotations
smoke_lb_address
smoke_tenant_pool
smoke_flightsql
smoke_quack_tls
smoke_in_cluster_telemetry_checks loki
smoke_failover
smoke_pod_security
smoke_allow_list

step "PASS"
PASSED=1
