#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# End-to-end check of terraform/azure/kubernetes in your Azure subscription:
# applies the stack (cluster, Flexible Server, storage account, identities,
# Azure Monitor), runs the shared cluster checks of
# terraform/modules/qod-kubernetes/tests/smoke-lib.sh, then the AKS checks
# (Workload Identity to Blob, the query pool, Azure Monitor metrics and
# Application Insights logs), and destroys everything. It creates billable
# resources for about 45 minutes.
#
# Needs terraform, az (logged in), kubectl, duckdb, qod (uvx qod), openssl,
# curl, perl.
#
# Inputs (environment):
#   ARM_SUBSCRIPTION_ID required. The subscription to use; must be the az
#                       CLI's current one too.
#   CLIENT_CIDR         required. This machine's public address as /32
#                       (example 203.0.113.7/32). Becomes operator_cidr (the
#                       API server allow-list) and flightsql_allowed_cidrs.
#   LOCATION            optional. Azure region (default francecentral, where AKS
#                       was validated live for QoD).
#   NAME_PREFIX         optional. Resource name prefix (default qodsmoke).
#   TFVARS_EXTRA        optional. A tfvars file layered over the script's
#                       defaults (sizes, object_storage_tier...). It may not
#                       set operator_cidr, flightsql_allowed_cidrs, location
#                       or name_prefix (the script owns them).
#   READY_TIMEOUT       optional. Bound, in seconds, on every readiness, role
#                       propagation and teardown wait (default 1800).
#   KEEP=1              skip teardown; the run prints its work directory and
#                       how to destroy the stack.
#
# The run never reads or writes Terraform files in this checkout, and never
# touches ~/.kube/config: it copies the stack and its modules into a
# temporary directory and writes the kubeconfig there.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../../../.." && pwd)"
READY_TIMEOUT="${READY_TIMEOUT:-1800}"
LOCATION="${LOCATION:-francecentral}"
NAME_PREFIX="${NAME_PREFIX:-qodsmoke}"
export DUCKDB="${DUCKDB:-duckdb}"
# az monitor log-analytics comes from an extension on some CLI versions:
# install it without a prompt.
export AZURE_EXTENSION_USE_DYNAMIC_INSTALL=yes_without_prompt
# shellcheck disable=SC2034 # read by smoke-lib.sh
STACK_NAMESPACES="qod qod-telemetry"

# shellcheck source=../../../modules/qod-kubernetes/tests/smoke-lib.sh
. "$REPO/terraform/modules/qod-kubernetes/tests/smoke-lib.sh"

# --- inputs ---------------------------------------------------------------------
[ -n "${ARM_SUBSCRIPTION_ID:-}" ] || fail "set ARM_SUBSCRIPTION_ID"
[ -n "${CLIENT_CIDR:-}" ] || fail "set CLIENT_CIDR (your public address, for example 203.0.113.7/32)"
[ "$(az account show --query id -o tsv)" = "$ARM_SUBSCRIPTION_ID" ] \
  || fail "the az CLI's current subscription is not ARM_SUBSCRIPTION_ID: az account set --subscription $ARM_SUBSCRIPTION_ID"
EXTRA=""
if [ -n "${TFVARS_EXTRA:-}" ]; then
  [ -f "$TFVARS_EXTRA" ] || fail "TFVARS_EXTRA $TFVARS_EXTRA is not a file"
  EXTRA="$(abspath "$TFVARS_EXTRA")"
  # Every key must be a stack variable, and none of the ones the script owns.
  smoke_check_tfvars "$EXTRA" terraform/azure/kubernetes \
    operator_cidr flightsql_allowed_cidrs location name_prefix
fi
RG="$NAME_PREFIX-rg"
[ "$(az group exists --name "$RG")" = false ] || fail "resource group $RG already exists: pick another NAME_PREFIX"

step "preflight: resource providers"
[ "$(az provider show --namespace Microsoft.Monitor --query registrationState -o tsv)" = Registered ] \
  || fail "Microsoft.Monitor is not registered: az provider register --namespace Microsoft.Monitor --wait"

# The signed-in principal reads the workspace's Prometheus endpoint.
if [ "$(az account show --query user.type -o tsv)" = servicePrincipal ]; then
  READER_ID="$(az ad sp show --id "$(az account show --query user.name -o tsv)" --query id -o tsv)"
else
  READER_ID="$(az ad signed-in-user show --query id -o tsv)"
fi

WORK="$(mktemp -d)"
STACK="$WORK/tree/terraform/azure/kubernetes"
TF=(terraform -chdir="$STACK")
export KUBECONFIG="$WORK/kubeconfig"

# Var files, later ones win: the script's defaults, TFVARS_EXTRA, then the
# script's own.
cat > "$WORK/defaults.tfvars" <<EOF
query_default_cpu     = "250m"
query_default_memory  = "1Gi"
monitoring_reader_ids = ["$READER_ID"]
EOF
VARFILES=(-var-file="$WORK/defaults.tfvars")
[ -n "$EXTRA" ] && { cp "$EXTRA" "$WORK/extra.tfvars"; VARFILES+=(-var-file="$WORK/extra.tfvars"); }
VARFILES+=(-var-file="$WORK/smoke.tfvars")
write_vars() {
  cat > "$WORK/smoke.tfvars" <<EOF
location                = "$LOCATION"
name_prefix             = "$NAME_PREFIX"
operator_cidr           = "$CLIENT_CIDR"
flightsql_allowed_cidrs = ["$1"]
EOF
}

# Until the teardown trap below takes over, only $WORK exists. No exit
# before PASS is a success: a bash error can leave $? at 0 in the trap.
trap 'rc=$?; stop_forwards; rm -rf "$WORK"; exit $((rc ? rc : 1))' EXIT

step "copy the stack and its modules into $WORK/tree"
# No .terraform, state or tfvars; the stack's lock file must be there.
smoke_copy_tree terraform/azure/kubernetes terraform/azure/modules terraform/modules/qod-kubernetes
write_vars "$CLIENT_CIDR"
"${TF[@]}" init -input=false -lockfile=readonly >/dev/null

# The vCPU the configured pools need, per quota family and in total, from
# the sizes and counts the var files set (TFVARS_EXTRA may change them).
step "preflight: vCPU quota in $LOCATION for the configured pools"
tfvar() { echo "var.$1" | "${TF[@]}" console "${VARFILES[@]}" | tr -d '"'; }
# sku_info SIZE: prints the quota family, then the vCPUs, of a VM size in
# $LOCATION, one per line (az -o tsv prints a list one item per line).
sku_info() {
  az vm list-skus --location "$LOCATION" --resource-type virtualMachines --size "$1" \
    --query "[?name=='$1'] | [0].[family, capabilities[?name=='vCPUs'] | [0].value]" -o tsv
}
# check_quota NAME NEED WHAT: fails unless quota row NAME exists in
# $LOCATION and has NEED vCPU free.
check_quota() {
  local row used limit
  row="$(az vm list-usage --location "$LOCATION" --query "[?name.value=='$1'] | [0].[currentValue, limit]" -o tsv)"
  [ -n "$row" ] || fail "az vm list-usage lists no $1 quota in $LOCATION: cannot check the $2 vCPU $3 needs"
  { read -r used; read -r limit || true; } <<<"$row"
  echo "quota $1: $used used of $limit, $2 needed ($3)"
  [ $((limit - used)) -ge "$2" ] || fail "$1 has $((limit - used)) vCPU free; $3 needs $2"
}
SYS_SIZE="$(tfvar system_vm_size)"
SYS_COUNT="$(tfvar system_node_count)"
Q_SIZE="$(tfvar query_vm_size)"
Q_COUNT="$(tfvar query_node_count)"
{ read -r SYS_FAMILY; read -r SYS_VCPU || true; } <<<"$(sku_info "$SYS_SIZE")"
[ -n "${SYS_VCPU:-}" ] || fail "$SYS_SIZE is not offered in $LOCATION (az vm list-skus)"
{ read -r Q_FAMILY; read -r Q_VCPU || true; } <<<"$(sku_info "$Q_SIZE")"
[ -n "${Q_VCPU:-}" ] || fail "$Q_SIZE is not offered in $LOCATION (az vm list-skus)"
# The system pool counts one surge node (max_surge = 1), as during an upgrade;
# the query pool upgrades without one.
SYS_NEED=$((SYS_VCPU * (SYS_COUNT + 1)))
Q_NEED=$((Q_VCPU * Q_COUNT))
if [ "$SYS_FAMILY" = "$Q_FAMILY" ]; then
  check_quota "$SYS_FAMILY" $((SYS_NEED + Q_NEED)) "both pools"
else
  check_quota "$SYS_FAMILY" "$SYS_NEED" "the system pool, $SYS_COUNT x $SYS_SIZE plus a surge node"
  check_quota "$Q_FAMILY" "$Q_NEED" "the query pool, $Q_COUNT x $Q_SIZE"
fi
check_quota cores $((SYS_NEED + Q_NEED)) "the regional total"

# Azure resources of the stack left after destroy: its resource groups (the
# stack's, AKS's node group, the Azure Monitor workspace's managed group).
azure_leftovers() {
  local g
  for g in "$RG" "MC_${RG}_${NAME_PREFIX}-aks_${LOCATION}" "MA_${NAME_PREFIX}-amw_${LOCATION}_managed"; do
    [ "$(az group exists --name "$g" 2>/dev/null || echo true)" = false ] || echo "group/$g"
  done
}

teardown() {
  local status=$? left="" i stuck
  set +e
  stop_forwards
  if [ "${KEEP:-0}" = 1 ]; then
    echo "KEEP=1: the stack stays in $RG, its state in $WORK"
    echo "  clean up: ${TF[*]} destroy -auto-approve ${VARFILES[*]}; rm -rf $WORK"
    [ "$PASSED" = 1 ] || exit $((status ? status : 1))
    exit "$status"
  fi
  step "teardown"
  if [ -f "$WORK/smoke.tfvars" ]; then
    # 1. QoD alone, while the cluster still runs: its LoadBalancer Services
    #    take the Azure load balancer rules and public IPs with them.
    if "${TF[@]}" state list 2>/dev/null | grep -q '^module\.qod\.'; then
      if ! "${TF[@]}" destroy -auto-approve -input=false -target=module.qod "${VARFILES[@]}" >"$WORK/destroy-qod.log" 2>&1; then
        tail -40 "$WORK/destroy-qod.log"
        echo "FAIL: destroying module.qod failed; its state stays in $WORK"
        echo "  retry: ${TF[*]} destroy -auto-approve ${VARFILES[*]}; rm -rf $WORK"
        exit 1
      fi
      if [ -s "$KUBECONFIG" ] && ! smoke_wait_no_leftovers; then
        stuck="$(tr ' ' '\n' <<<"$LEFT" | sed -n 's#^service/##p')"
        # shellcheck disable=SC2086 # one Service per word
        [ -n "$stuck" ] && explain_stuck_lbs $stuck
        echo "FAIL: left in the cluster after module.qod went: $LEFT; the state stays in $WORK"
        exit 1
      fi
    fi
    # 2. Everything else.
    if ! "${TF[@]}" destroy -auto-approve -input=false "${VARFILES[@]}" >"$WORK/destroy.log" 2>&1; then
      tail -40 "$WORK/destroy.log"
      echo "FAIL: terraform destroy failed; its state stays in $WORK"
      echo "  retry: ${TF[*]} destroy -auto-approve ${VARFILES[*]}; rm -rf $WORK"
      exit 1
    fi
  fi
  # Resource group deletion finishes after destroy returns for managed groups.
  for i in $(seq 1 $((READY_TIMEOUT / 15))); do
    left="$(azure_leftovers | tr '\n' ' ')"
    [ -z "$left" ] && break
    sleep 15
  done
  rm -rf "$WORK"
  if [ -n "$left" ]; then echo "FAIL: left after destroy: $left"; exit 1; fi
  echo "teardown: destroy succeeded; no resource group of the stack left ($RG, its MC_ and MA_ groups)"
  # Only a run that printed PASS succeeds: a bash error (a syntax error
  # while the script is edited mid-run) can leave $? at 0 here.
  [ "$PASSED" = 1 ] || exit $((status ? status : 1))
  exit "$status"
}
PASSED=0
trap teardown EXIT

# --- apply ------------------------------------------------------------------------

step "apply in $LOCATION (allowed: $CLIENT_CIDR)"
"${TF[@]}" apply -auto-approve -input=false "${VARFILES[@]}" 2>&1 | tee "$WORK/apply.log"
grep -q 'undeclared variable' "$WORK/apply.log" && fail "a var file sets a variable the stack does not declare"
eval "$("${TF[@]}" output -raw kubeconfig_command | sed "s#--file kubeconfig#--file $KUBECONFIG#")"
kubectl version >/dev/null || fail "cannot reach the cluster's API server from here"
# shellcheck disable=SC2034 # read by smoke-lib.sh
CONTEXT="$(kubectl config current-context)"

# --- shared checks (terraform/modules/qod-kubernetes/tests/smoke-lib.sh) ---------
smoke_managers_ready
smoke_api_egress skip    # the module default kube_api, IMDS excepted
smoke_client_lb
smoke_tenant_pool
smoke_flightsql
smoke_quack_tls

# --- AKS checks -------------------------------------------------------------------

step "Workload Identity: the service account and the query pods"
CLIENT_ID="$("${TF[@]}" output -raw qod_client_id)"
[ "$(kubectl -n qod get sa qod-quack-on-demand -o jsonpath='{.metadata.annotations.azure\.workload\.identity/client-id}')" = "$CLIENT_ID" ] \
  || fail "the QoD service account does not carry QoD's client id"
QPODS="$(kubectl -n qod get pods -l azure.workload.identity/use=true -o name)"
[ -n "$QPODS" ] || fail "no query pod is labelled azure.workload.identity/use=true"
for p in $QPODS; do
  kubectl -n qod get "$p" -o jsonpath='{.spec.containers[*].env[*].name}' | grep -qw AZURE_FEDERATED_TOKEN_FILE \
    || fail "$p got no AZURE_FEDERATED_TOKEN_FILE: the Workload Identity webhook did not mutate it"
done
echo "query pods with a federated token: $(echo "$QPODS" | wc -l | tr -d ' ')"

step "Blob writes signed with Entra ID (storage account metrics)"
ACCOUNT_ID="$(az storage account show --resource-group "$RG" --name "$("${TF[@]}" output -raw storage_account)" --query id -o tsv)"
[ "$(az storage account show --ids "$ACCOUNT_ID" --query allowSharedKeyAccess -o tsv)" = false ] \
  || fail "the storage account still allows shared keys"
# Platform metrics lag a few minutes.
oauth=0
for i in $(seq 1 60); do
  oauth="$(az monitor metrics list --resource "$ACCOUNT_ID" --metric Transactions --interval PT1M \
    --start-time "$(date -u -v-60M +%Y-%m-%dT%H:%MZ 2>/dev/null || date -u -d '-60 min' +%Y-%m-%dT%H:%MZ)" \
    --filter "Authentication eq 'OAuth'" --aggregation Total \
    --query "sum(value[0].timeseries[0].data[].total)" -o tsv 2>/dev/null || echo 0)"
  [ "${oauth%.*}" -gt 0 ] 2>/dev/null && break
  sleep 10
done
[ "${oauth%.*}" -gt 0 ] 2>/dev/null || fail "no OAuth transaction on the storage account after 10 minutes"
echo "storage transactions signed with Entra ID: ${oauth%.*}"

step "PostgreSQL egress narrowed to the delegated subnet"
PG_CIDR="$(echo 'local.pg_subnet_cidr' | "${TF[@]}" console "${VARFILES[@]}" | tr -d '"')"
kubectl -n qod get networkpolicy -o jsonpath='{range .items[*]}{range .spec.egress[*]}{range .to[*]}{.ipBlock.cidr}{"\n"}{end}{end}{end}' \
  | grep -qx "$PG_CIDR" || fail "no NetworkPolicy in qod narrows egress to $PG_CIDR"
echo "PostgreSQL egress: $PG_CIDR"

step "query pool: ephemeral OS disk, a placed pool's pod runs there and reads the table"
[ "$(az aks nodepool show --resource-group "$RG" --cluster-name "$NAME_PREFIX-aks" --name query --query osDiskType -o tsv)" = Ephemeral ] \
  || fail "the query pool's OS disk is not ephemeral"
QNODE="$(kubectl get nodes -l qod.starlake.ai/pool=query -o jsonpath='{.items[0].metadata.name}')"
[ -n "$QNODE" ] || fail "no node carries qod.starlake.ai/pool=query"
PLACEMENT="$(echo 'jsonencode(local.query_placement)' | "${TF[@]}" console "${VARFILES[@]}")"
port_forward REST_PORT qod svc/qod-quack-on-demand 20900
PF="${PIDS[${#PIDS[@]}-1]}"
alive "$PF"
TOKEN="$(printf '{"username":"admin","password":"%s"}' "$ADMIN_PASSWORD" \
  | curl -fsS -X POST -H 'Content-Type: application/json' --data-binary @- "http://127.0.0.1:$REST_PORT/api/auth/login" \
  | perl -MJSON::PP -e 'print decode_json(join "", <STDIN>)->{token}')"
[ -n "$TOKEN" ] || fail "admin login through the REST API failed"
perl -MJSON::PP -e '
  my $placement = decode_json(JSON::PP->new->allow_nonref->decode($ARGV[0]));
  print encode_json({
    tenant => "acme", tenantDb => "acme_lake", pool => "q", size => 1,
    roleDistribution => { writeonly => 0, readonly => 0, dual => 1 },
    idleTimeoutSec => -1, maxConcurrentPerNode => 0, disabled => JSON::PP::false,
    cpu => "1", memory => "4Gi", podTemplateYaml => "", startSuspended => JSON::PP::false,
    cohorts => [{ placement => $placement, distribution => { writeonly => 0, readonly => 0, dual => 1 } }],
  });
' "$PLACEMENT" | curl -fsS -X POST -H 'Content-Type: application/json' -H "X-API-Key: $TOKEN" \
  --data-binary @- "http://127.0.0.1:$REST_PORT/api/pool/create" >/dev/null || fail "creating pool q with the query placement failed"
stop_forwards
for i in $(seq 1 $((READY_TIMEOUT / 10))); do
  [ -n "$(kubectl -n qod get pods --field-selector "spec.nodeName=$QNODE,status.phase=Running" -o name)" ] && break
  [ "$i" = $((READY_TIMEOUT / 10)) ] && fail "no QoD pod runs on the query node $QNODE"
  sleep 10
done
port_forward REST_PORT qod svc/qod-quack-on-demand 20900
PF="${PIDS[${#PIDS[@]}-1]}"
echo "$ADMIN_PASSWORD" | HOME="$WORK" qod login --url "http://127.0.0.1:$REST_PORT" --password-stdin
for i in $(seq 1 $((READY_TIMEOUT / 10))); do
  alive "$PF"
  echo "$ADMIN_PASSWORD" | HOME="$WORK" QOD_HOST="$LB" QOD_PORT=31338 qod sql --tenant acme --pool q --superuser "SELECT count(*) AS n FROM t" 2>"$WORK/q.err" | grep -qw 1000 && break
  [ "$i" = $((READY_TIMEOUT / 10)) ] && { cat "$WORK/q.err"; fail "pool q on the query node never read t"; }
  sleep 10
done
stop_forwards
echo "pool q runs on $QNODE and reads t from Blob"

step "Azure Monitor: QoD metrics in the workspace"
QUERY_ENDPOINT="$("${TF[@]}" output -raw prometheus_query_endpoint)"
# Managed Prometheus answers HTTP 501 to a selector without exactly one
# metric name ({job="..."} alone): ask for a series QoD emits itself (up
# would only prove the scrape).
metrics=0
for i in $(seq 1 $((READY_TIMEOUT / 20))); do
  PROM_TOKEN="$(az account get-access-token --resource https://prometheus.monitor.azure.com --query accessToken -o tsv)"
  reply="$(curl -sS --max-time 20 -H "Authorization: Bearer $PROM_TOKEN" \
    --data-urlencode 'query=count(process_uptime_seconds{job="quack-on-demand"})' "$QUERY_ENDPOINT/api/v1/query" 2>&1 || true)"
  grep -q '"result":\[{' <<<"$reply" && { metrics=1; break; }
  # A rejected query never turns into a result: stop at once.
  grep -q '"status":"error"' <<<"$reply" && fail "the Azure Monitor workspace rejected the query: $reply"
  sleep 20
done
[ "$metrics" = 1 ] || fail "no quack-on-demand series in the Azure Monitor workspace (last reply: ${reply:-none})"
echo "metrics found after about $(( (i - 1) * 20 )) s"

step "Application Insights: QoD logs in Log Analytics"
LAW_ID="$("${TF[@]}" output -raw log_analytics_workspace_id)"
logs=0
for i in $(seq 1 $((READY_TIMEOUT / 20))); do
  n="$(az monitor log-analytics query --workspace "$LAW_ID" \
    --analytics-query 'AppTraces | where TimeGenerated > ago(2h) | count' --query '[0].Count' -o tsv 2>/dev/null || echo 0)"
  [ "${n:-0}" -gt 0 ] 2>/dev/null && { logs=1; break; }
  sleep 20
done
[ "$logs" = 1 ] || fail "no log line in AppTraces"
echo "AppTraces rows in the last 2 hours: $n"

# --- shared checks, continued -------------------------------------------------------
smoke_failover
smoke_pod_security
smoke_allow_list

step "PASS"
PASSED=1
