#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# End-to-end check of terraform/ovhcloud/kubernetes in a real OVH Public Cloud
# project. It creates the whole stack (vRack network and gateway, MKS with a
# system and a query node pool, private managed PostgreSQL, a bucket and its
# S3 user, QoD), runs the shared cluster checks of
# terraform/modules/qod-kubernetes/tests/smoke-lib.sh and the OVH checks
# below, destroys everything, and proves through the OVH API that nothing the
# run created is left. It is billed while it runs: about 1 hour.
#
# Needs terraform, kubectl, jq, curl 7.75+ (--aws-sigv4), python3, openssl,
# perl, duckdb and qod (uvx qod).
#
# Inputs (environment):
#   OVH_ENDPOINT, OVH_APPLICATION_KEY, OVH_APPLICATION_SECRET, OVH_CONSUMER_KEY
#                   required. OVH API credentials, for Terraform and the proof.
#   SERVICE_NAME    required. The Public Cloud project id (32 hex characters).
#                   It reaches Terraform as TF_VAR_service_name, never a file.
#   CLIENT_CIDR     required. This machine's public IP as /32, for example
#                   203.0.113.7/32. Becomes flightsql_allowed_cidrs.
#   TIER            optional. object_storage_tier: high_performance (default,
#                   checks the class of the files QoD writes) or standard.
#   TFVARS_EXTRA    optional. A tfvars file layered over the defaults: region,
#                   plan, availability_zone, s3_region, system_pool, query_pool,
#                   db_region, vlan_id... It may not set service_name,
#                   db_deletion_protection, flightsql_allowed_cidrs,
#                   object_storage_tier or telemetry_ldp*.
#   LDP_HOST, LDP_TOKEN, LDP_STREAM_ID, LDP_SEARCH_AUTH
#                   optional, all four or none. Ship the logs to that Logs Data
#                   Platform stream (host like gra1.logs.ovh.com, the stream's
#                   write token, its Graylog id) and check they arrive, with
#                   LDP_SEARCH_AUTH = "user:password" of the LDP account or
#                   "token:<read token>". Use a stream dedicated to this test.
#   READY_TIMEOUT   optional. Bound, in seconds, on each wait (default 1500).
#   MIN_QUERY_DISK_GB optional. Smallest root disk accepted on the query node
#                   (default 300; c3-32 has 400).
#   KEEP=1          skip teardown: everything stays, and is billed.
#
# The run never reads or writes Terraform files in this checkout: it copies the
# stack and the modules into a temporary directory and keeps its state there.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../../../.." && pwd)"
STACK_SRC="$REPO/terraform/ovhcloud/kubernetes"
READY_TIMEOUT="${READY_TIMEOUT:-1500}"
TIER="${TIER:-high_performance}"
MIN_QUERY_DISK_GB="${MIN_QUERY_DISK_GB:-300}"
export DUCKDB="${DUCKDB:-duckdb}"
STACK_NAMESPACES="qod qod-telemetry"
ECHO_NS="qod-smoke-echo"
APPLIED=0

# shellcheck source=../../../modules/qod-kubernetes/tests/smoke-lib.sh
. "$REPO/terraform/modules/qod-kubernetes/tests/smoke-lib.sh"

# --- inputs ---------------------------------------------------------------------
for v in OVH_ENDPOINT OVH_APPLICATION_KEY OVH_APPLICATION_SECRET OVH_CONSUMER_KEY SERVICE_NAME CLIENT_CIDR; do
  [ -n "${!v:-}" ] || fail "set $v (see the header of $0)"
done
echo "$SERVICE_NAME" | grep -Eq '^[0-9a-f]{32}$' || fail "SERVICE_NAME must be the 32-character hex project id"
case "$TIER" in standard | high_performance) ;; *) fail "TIER must be standard or high_performance" ;; esac
LDP=0
if [ -n "${LDP_HOST:-}${LDP_TOKEN:-}${LDP_STREAM_ID:-}${LDP_SEARCH_AUTH:-}" ]; then
  [ -n "${LDP_HOST:-}" ] && [ -n "${LDP_TOKEN:-}" ] && [ -n "${LDP_STREAM_ID:-}" ] && [ -n "${LDP_SEARCH_AUTH:-}" ] \
    || fail "LDP_HOST, LDP_TOKEN, LDP_STREAM_ID and LDP_SEARCH_AUTH go together"
  LDP=1
fi
for t in terraform kubectl jq curl python3 openssl perl "$DUCKDB" qod; do
  command -v "$t" >/dev/null || fail "$t is not on PATH"
done
curl --help all 2>/dev/null | grep -q -- '--aws-sigv4' || fail "curl has no --aws-sigv4 (curl 7.75 or later)"
EXTRA=""
if [ -n "${TFVARS_EXTRA:-}" ]; then
  [ -f "$TFVARS_EXTRA" ] || fail "TFVARS_EXTRA $TFVARS_EXTRA is not a file"
  EXTRA="$TFVARS_EXTRA"
  # Every key a stack variable, none of those the script owns.
  smoke_check_tfvars "$EXTRA" terraform/ovhcloud/kubernetes \
    service_name db_deletion_protection flightsql_allowed_cidrs object_storage_tier \
    telemetry_ldp telemetry_ldp_token
fi

# Never a file: the project id and the LDP token reach Terraform through the
# environment only.
export TF_VAR_service_name="$SERVICE_NAME"
[ "$LDP" = 1 ] && export TF_VAR_telemetry_ldp_token="$LDP_TOKEN"

WORK="$(mktemp -d)"
STACK="$WORK/tree/terraform/ovhcloud/kubernetes"
# kubectl reads this cluster's kubeconfig only, never ~/.kube/config: it does
# not exist until the apply, so a failure before then reaches no cluster.
export KUBECONFIG="$WORK/kubeconfig"
TF=(terraform -chdir="$STACK")

SUFFIX="$(openssl rand -hex 2)"
cat > "$WORK/defaults.tfvars" <<EOF
name                   = "qod-smoke-$SUFFIX"
db_deletion_protection = false
object_storage_tier    = "$TIER"
query_default_cpu      = "250m"
query_default_memory   = "1Gi"
EOF
[ "$LDP" = 1 ] && printf 'telemetry_ldp = { host = "%s" }\n' "$LDP_HOST" >> "$WORK/defaults.tfvars"
VARFILES=(-var-file="$WORK/defaults.tfvars")
[ -n "$EXTRA" ] && { cp "$EXTRA" "$WORK/extra.tfvars"; VARFILES+=(-var-file="$WORK/extra.tfvars"); }
VARFILES+=(-var-file="$WORK/smoke.tfvars")
# smoke_allow_list calls write_vars with the range to allow, then re-applies.
write_vars() {
  cat > "$WORK/smoke.tfvars" <<EOF
flightsql_allowed_cidrs = ["$1"]
EOF
}

# --- helpers ----------------------------------------------------------------------

ovh_get() { python3 -I "$STACK_SRC/tests/ovh-api-get.py" "$1"; }
# ovh_list PATH JQ: one line per resource, or a failure (never an empty answer).
ovh_list() {
  local json
  json="$(ovh_get "$1")" || return 1
  printf '%s' "$json" | jq -r "$2"
}
# Everything this stack can create, one "kind id name" line each, sorted.
inventory() {
  local p="/cloud/project/$SERVICE_NAME" s
  s="$(printf '%s' "$S3_REGION" | tr '[:lower:]' '[:upper:]')"
  {
    ovh_list "$p/kube" '.[] | "kube \(.)"' &&
      ovh_list "$p/instance?region=$REGION" '.[] | "instance \(.id) \(.name)"' &&
      ovh_list "$p/region/$REGION/loadbalancing/loadbalancer" '.[] | "loadbalancer \(.id) \(.name)"' &&
      ovh_list "$p/region/$REGION/floatingip" '.[] | "floatingip \(.id) \(.ip)"' &&
      ovh_list "$p/region/$REGION/gateway" '.[] | "gateway \(.id) \(.name)"' &&
      ovh_list "$p/network/private" '.[] | "network \(.id) \(.name)"' &&
      ovh_list "$p/region/$REGION/network" '.[] | "regionnetwork \(.id) \(.name)"' &&
      ovh_list "$p/volume" '.[] | "volume \(.id) \(.name)"' &&
      ovh_list "$p/database/postgresql" '.[] | "database \(.)"' &&
      ovh_list "$p/user" '.[] | "user \(.id) \(.description)"' &&
      ovh_list "$p/region/$s/storage" '.[] | "bucket \(.name)"'
  } >"$WORK/inventory.raw" || return 1
  LC_ALL=C sort "$WORK/inventory.raw"
}
# tf_eval EXPR: a string expression as the var files make it (console prints
# it JSON-quoted). tf_var NAME: a string variable.
tf_eval() { echo "$1" | "${TF[@]}" console "${VARFILES[@]}" | jq -r .; }
tf_var() { tf_eval "var.$1"; }
# write_kubeconfig: the cluster's kubeconfig from the state into $KUBECONFIG
# (mode 600); fails, leaving no file, while the state holds none.
write_kubeconfig() {
  local kc
  kc="$(state_value ovh_cloud_project_kube.this '.kubeconfig // empty')" && [ -n "$kc" ] || { rm -f "$WORK/kubeconfig"; return 1; }
  (
    umask 077
    printf '%s\n' "$kc" >"$WORK/kubeconfig"
  )
}
# state_value ADDRESS JQ: an attribute from the state (sensitive ones included).
# It walks the modules only: resource values can hold a "resources" key of
# their own (null in QoD's Helm releases), which a recursive search trips on.
state_value() {
  "${TF[@]}" show -json | jq -r --arg a "$1" \
    "[.values.root_module | recurse(.child_modules[]?) | .resources[]? | select(.address == \$a)][0].values | $2"
}
in_cidr() {
  python3 -I -c 'import ipaddress, sys; sys.exit(0 if ipaddress.ip_address(sys.argv[1]) in ipaddress.ip_network(sys.argv[2]) else 1)' "$1" "$2"
}
# s3_curl ARGS...: SigV4-signed request with the bucket's keys, read from curl's
# config on stdin so they never show in the process list.
s3_curl() {
  printf 'user = "%s:%s"\n' "$S3_AK" "$S3_SK" | curl -fsS -K - --aws-sigv4 "aws:amz:$S3_REGION:s3" "$@"
}
lb_services() {
  kubectl get svc -A -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' 2>/dev/null || true
}

teardown() {
  local status=$? left="" stuck
  set +e
  stop_forwards
  if [ "${KEEP:-0}" = 1 ]; then
    echo "KEEP=1: the stack stays in project $SERVICE_NAME (billed), its state in $WORK"
    echo "  clean up: TF_VAR_service_name=... ${TF[*]} destroy -auto-approve ${VARFILES[*]}; rm -rf $WORK"
    [ "$PASSED" = 1 ] || exit $((status ? status : 1))
    exit "$status"
  fi
  step "teardown"
  # An apply that failed after the cluster was created never wrote the
  # kubeconfig: write it now, so the checks below still reach the cluster.
  # KUBECONFIG stays $WORK/kubeconfig, never ~/.kube/config.
  if [ "$APPLIED" = 1 ] && [ ! -s "$WORK/kubeconfig" ] \
    && "${TF[@]}" state list 2>/dev/null | grep -qx 'ovh_cloud_project_kube\.this'; then
    write_kubeconfig || echo "WARN: the state holds no kubeconfig; the leftover check is skipped"
  fi
  if [ -s "$WORK/kubeconfig" ] && kubectl get namespace "$ECHO_NS" >/dev/null 2>&1; then
    kubectl delete namespace "$ECHO_NS" --timeout="${READY_TIMEOUT}s" >/dev/null 2>&1 \
      || echo "WARN: namespace $ECHO_NS did not go; destroy may then fail on the network"
  fi
  if [ "$APPLIED" = 1 ]; then
    # 1. QoD alone, while the cluster still runs: its LoadBalancer Services
    #    take the Octavia load balancers and their floating IPs with them.
    if "${TF[@]}" state list 2>/dev/null | grep -q '^module\.qod\.'; then
      if ! "${TF[@]}" destroy -auto-approve -input=false -target=module.qod "${VARFILES[@]}" >"$WORK/destroy-qod.log" 2>&1; then
        tail -40 "$WORK/destroy-qod.log"
        echo "FAIL: destroying module.qod failed; its state stays in $WORK"
        echo "  retry: TF_VAR_service_name=... ${TF[*]} destroy -auto-approve ${VARFILES[*]}; rm -rf $WORK"
        exit 1
      fi
      if [ -s "$WORK/kubeconfig" ] && ! smoke_wait_no_leftovers; then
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
      stuck="$(lb_services | grep -E "^($(echo "$STACK_NAMESPACES $ECHO_NS" | tr ' ' '|'))/" || true)"
      # shellcheck disable=SC2086 # one Service per word
      [ -n "$stuck" ] && explain_stuck_lbs $stuck
      echo "FAIL: terraform destroy failed; its state stays in $WORK"
      echo "  after the cleanup above, retry: TF_VAR_service_name=... ${TF[*]} destroy -auto-approve ${VARFILES[*]}; rm -rf $WORK"
      exit 1
    fi
  fi
  if [ -f "$WORK/baseline.txt" ]; then
    # OVH deletes some resources (users, gateways) a little after the call.
    for _ in $(seq 1 $((READY_TIMEOUT / 20))); do
      if inventory >"$WORK/after.txt" 2>"$WORK/inventory.err"; then
        left="$(LC_ALL=C comm -13 "$WORK/baseline.txt" "$WORK/after.txt")"
      else
        left="? the OVH API could not be listed: $(cat "$WORK/inventory.err")"
      fi
      [ -z "$left" ] && break
      sleep 20
    done
    if [ -n "$left" ]; then
      echo "FAIL: in the project after destroy, absent before the run:"
      printf '%s\n' "$left" | sed 's/^/  /'
      echo "  logs and state stay in $WORK"
      exit 1
    fi
    echo "teardown: destroy succeeded; the OVH API lists nothing this run created (clusters, instances, load balancers, floating IPs, gateways, networks, regional networks, volumes, databases, users, buckets)"
  fi
  rm -rf "$WORK"
  # Only a run that reached PASS succeeds: a bash error (a syntax error while
  # the script is edited mid-run) can leave $? at 0 in this trap.
  [ "$PASSED" = 1 ] || exit $((status ? status : 1))
  exit "$status"
}
PASSED=0
trap teardown EXIT

# --- run --------------------------------------------------------------------------

step "copy the stack and the modules into $WORK/tree"
smoke_copy_tree terraform/ovhcloud/kubernetes terraform/ovhcloud/modules terraform/modules/qod-kubernetes
write_vars "$CLIENT_CIDR"
"${TF[@]}" init -input=false -lockfile=readonly >/dev/null
REGION="$(tf_var region)"
S3_REGION="$(tf_var s3_region)"
PLAN="$(tf_var plan)"

step "inventory of project resources before the run ($REGION, $S3_REGION)"
inventory >"$WORK/baseline.txt" || fail "cannot list the project through the OVH API (credentials, rights?)"
echo "$(wc -l <"$WORK/baseline.txt" | tr -d ' ') resources already there; they are left alone"

step "plan: every var-file key must be a stack variable"
"${TF[@]}" plan -input=false "${VARFILES[@]}" -out="$WORK/tfplan" >"$WORK/plan.log" 2>&1 || { tail -40 "$WORK/plan.log"; fail "terraform plan failed"; }
if grep -q 'undeclared variable' "$WORK/plan.log"; then
  grep -A3 'undeclared variable' "$WORK/plan.log"
  fail "a var file sets a variable the stack does not declare"
fi

step "apply (network, MKS, PostgreSQL, bucket, QoD: about 30 minutes)"
APPLIED=1
APPLY_START="$(date +%s)"
"${TF[@]}" apply -input=false "$WORK/tfplan" 2>&1 | tee "$WORK/apply.log"
write_kubeconfig || fail "the state holds no kubeconfig for ovh_cloud_project_kube.this"
kubectl version >/dev/null || fail "the kubeconfig from the state does not reach the cluster"

smoke_managers_ready

step "OVH: the query node (label, taint, local disk) runs no manager"
QN="$(kubectl get nodes -l qod.starlake.ai/pool=query -o jsonpath='{.items[0].metadata.name}')"
[ -n "$QN" ] || fail "no node labelled qod.starlake.ai/pool=query"
TAINTS="$(kubectl get node "$QN" -o jsonpath='{range .spec.taints[*]}{.key}={.value}:{.effect}{" "}{end}')"
case " $TAINTS " in *" qod.starlake.ai/query=true:NoSchedule "*) ;; *) fail "query node $QN lacks the taint (has: $TAINTS)" ;; esac
EPH="$(kubectl get node "$QN" -o jsonpath='{.status.capacity.ephemeral-storage}')"
DISK_GB="$(perl -e 'my %m = (Ki => 1024, Mi => 1024**2, Gi => 1024**3, Ti => 1024**4, k => 1e3, M => 1e6, G => 1e9, T => 1e12, "" => 1);
  $ARGV[0] =~ /^(\d+)([A-Za-z]*)$/ && exists $m{$2} or exit 1; printf "%d\n", $1 * $m{$2} / 1e9' "$EPH")" \
  || fail "cannot read the ephemeral-storage capacity of $QN ($EPH)"
echo "query node $QN: taint qod.starlake.ai/query=true:NoSchedule, root disk $DISK_GB GB"
[ "$DISK_GB" -ge "$MIN_QUERY_DISK_GB" ] || fail "query node root disk $DISK_GB GB < $MIN_QUERY_DISK_GB GB: query pods spill there"
case " $(kubectl -n qod get pod -l app.kubernetes.io/name=quack-on-demand -o jsonpath='{.items[*].spec.nodeName}') " in
  *" $QN "*) fail "a manager runs on the query node" ;;
esac

step "OVH: the kubernetes endpoint (plan $PLAN)"
EP="$(kubectl -n default get endpointslices -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[*].endpoints[*].addresses[*]}')"
EP_PORTS="$(kubectl -n default get endpointslices -l kubernetes.io/service-name=kubernetes -o jsonpath='{.items[*].ports[*].port}')"
echo "kubernetes endpoints: $EP ports: $EP_PORTS (stack kube_api: $(tf_eval 'jsonencode(var.kube_api.cidrs)'))"
if [ "$PLAN" = free ]; then
  [ "$EP" = 10.3.0.1 ] && [ "$EP_PORTS" = 6443 ] \
    || fail "the Free-plan kubernetes endpoint is no longer 10.3.0.1:6443: update kube_api's default"
fi

smoke_api_egress endpoints

step "OVH: the catalog is private (address in the subnet, seen from a manager; ip_restrictions)"
SUBNET="$("${TF[@]}" output -raw nodes_subnet_cidr)"
PG_HOST="$("${TF[@]}" output -raw postgres_host)"
# Resolved where QoD resolves it: inside a manager pod.
PG_IP="$(kubectl -n qod exec deploy/qod-quack-on-demand -- getent hosts "$PG_HOST" | awk 'NR == 1 { print $1 }')" || PG_IP=""
[ -n "$PG_IP" ] || fail "a manager pod cannot resolve $PG_HOST (getent hosts)"
DB_NODE_REGION="$(state_value module.postgres.ovh_cloud_project_database.pg '.nodes[0].region')"
DB_CLUSTER_ID="$(state_value module.postgres.ovh_cloud_project_database.pg '.id')"
# Exactly the subnet. Its status is printed, not required: on a private
# cluster OVH leaves the restriction in CREATING for good (seen live: still
# CREATING 40 minutes after the cluster was READY, while the managers in the
# subnet connected).
DB_RESTRICTIONS=""
DB_RESTRICTION_STATUS=""
for _ in $(seq 1 $((READY_TIMEOUT / 15))); do
  DB_JSON="$(ovh_get "/cloud/project/$SERVICE_NAME/database/postgresql/$DB_CLUSTER_ID")" || DB_JSON='{}'
  DB_RESTRICTIONS="$(printf '%s' "$DB_JSON" | jq -r '[.ipRestrictions[]? | .ip] | join(", ")')"
  DB_RESTRICTION_STATUS="$(printf '%s' "$DB_JSON" | jq -r '[.ipRestrictions[]? | .status] | join(", ")')"
  [ "$DB_RESTRICTIONS" = "$SUBNET" ] && break
  sleep 15
done
echo "database node region: $DB_NODE_REGION; $PG_HOST -> $PG_IP (from a manager); ip_restrictions: ${DB_RESTRICTIONS:-none listed} (status ${DB_RESTRICTION_STATUS:-none})"
in_cidr "$PG_IP" "$SUBNET" || fail "$PG_HOST resolves to $PG_IP in a manager pod, outside the private subnet $SUBNET"
[ "$DB_RESTRICTIONS" = "$SUBNET" ] \
  || fail "the database's ip_restrictions are \"${DB_RESTRICTIONS:-none}\", not exactly $SUBNET"
# Private for the API too: networkType "private" (on the vRack), not "public".
DB_NETWORK_TYPE="$(printf '%s' "$DB_JSON" | jq -r '.networkType // "none"')"
echo "database networkType: $DB_NETWORK_TYPE"
[ "$DB_NETWORK_TYPE" = private ] || fail "the database's networkType is $DB_NETWORK_TYPE, not private"

step "OVH: the address pods see behind an Octavia load balancer (vRack)"
# A throwaway echo Service, like QoD's client Service: LoadBalancer,
# externalTrafficPolicy Local, our range only. lb_snat_cidrs defaults to the
# subnet on the assumption that Octavia reaches the nodes from its port there.
kubectl create namespace "$ECHO_NS" >/dev/null
kubectl -n "$ECHO_NS" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: whoami
  labels: { app: whoami }
spec:
  containers:
    - name: whoami
      image: traefik/whoami:v1.10.3
      ports: [{ containerPort: 80 }]
      resources: { requests: { cpu: 10m, memory: 16Mi } }
---
apiVersion: v1
kind: Service
metadata:
  name: whoami
spec:
  type: LoadBalancer
  externalTrafficPolicy: Local
  loadBalancerSourceRanges: ["$CLIENT_CIDR"]
  selector: { app: whoami }
  ports: [{ port: 80, targetPort: 80 }]
EOF
kubectl -n "$ECHO_NS" wait --for=condition=Ready pod/whoami --timeout="${READY_TIMEOUT}s" >/dev/null
ECHO_LB=""
for _ in $(seq 1 $((READY_TIMEOUT / 5))); do
  ECHO_LB="$(kubectl -n "$ECHO_NS" get svc whoami -o jsonpath='{.status.loadBalancer.ingress[0].ip}')"
  [ -n "$ECHO_LB" ] && break
  sleep 5
done
[ -n "$ECHO_LB" ] || fail "the echo Service got no load balancer address in ${READY_TIMEOUT} s"
SRC=""
for _ in $(seq 1 $((READY_TIMEOUT / 10))); do
  SRC="$(curl -fsS --max-time 10 "http://$ECHO_LB/" 2>/dev/null | sed -n 's/^RemoteAddr: \(.*\):[0-9]*$/\1/p' | tr -d '\r')" || true
  [ -n "$SRC" ] && break
  sleep 10
done
[ -n "$SRC" ] || fail "no answer from the echo Service at $ECHO_LB"
GW_IP="$("${TF[@]}" output -raw gateway_egress_ip 2>/dev/null || true)"
echo "the pod saw $SRC (subnet $SUBNET, gateway $GW_IP)"
if ! in_cidr "$SRC" "$SUBNET"; then
  [ "$SRC" = "$GW_IP" ] && echo "that is the gateway's external IP: set lb_snat_cidrs = [\"$SRC/32\"] by default instead"
  fail "behind Octavia the pods see $SRC, outside lb_snat_cidrs' default ($SUBNET)"
fi
kubectl delete namespace "$ECHO_NS" --timeout="${READY_TIMEOUT}s" >/dev/null || fail "the echo namespace (and its load balancer) did not go"

smoke_read_credentials
smoke_lb_annotations
smoke_lb_address
smoke_tenant_pool
smoke_flightsql
smoke_quack_tls

step "OVH: storage class of the files QoD wrote (tier $TIER)"
S3_AK="$(kubectl -n qod get secret qod-s3 -o jsonpath='{.data.accessKey}' | base64 -d)"
S3_SK="$(kubectl -n qod get secret qod-s3 -o jsonpath='{.data.secretKey}' | base64 -d)"
BUCKET="$("${TF[@]}" output -raw bucket)"
IO="https://$BUCKET.s3.$S3_REGION.io.cloud.ovh.net"
# The whole bucket, which is this run's: QoD 0.16.1 writes a database's files
# under <bucket>/<database>/ (acme_lake/main/t/...), not under data_path's
# qod/ prefix.
s3_curl "$IO/?list-type=2" >"$WORK/list.xml" || fail "cannot list s3://$BUCKET through the io endpoint"
KEY="$(perl -ne 'while (/<Key>([^<]+\.parquet)<\/Key>/g) { print "$1\n" }' "$WORK/list.xml" | head -1)"
[ -n "$KEY" ] || fail "no parquet file in s3://$BUCKET after CREATE TABLE"
LISTED="$(perl -ne 'while (/<Contents>(.*?)<\/Contents>/g) { my $c = $1; print "$1\n" if $c =~ /\.parquet<\/Key>/ && $c =~ /<StorageClass>([^<]+)</ }' "$WORK/list.xml" | sort -u | tr '\n' ' ')"
CLASS="$(s3_curl -I "$IO/$KEY" | tr -d '\r' | sed -n 's/^[Xx]-[Aa]mz-[Ss]torage-[Cc]lass: //p')"
echo "s3://$BUCKET/$KEY: HEAD x-amz-storage-class ${CLASS:-absent (STANDARD)}; listing: $LISTED"
if [ "$TIER" = high_performance ]; then
  [ "$CLASS" = EXPRESS_ONEZONE ] || fail "a file written through the perf endpoint is not in High Performance (io reads it as EXPRESS_ONEZONE)"
else
  case "${CLASS:-STANDARD}" in STANDARD) ;; *) fail "a file written through the io endpoint is in $CLASS, not Standard" ;; esac
fi

if [ "$LDP" = 1 ]; then
  step "OVH: logs in Logs Data Platform, and no Loki"
  kubectl -n qod-telemetry get svc qod-loki >/dev/null 2>&1 && fail "Loki is installed although logs go to LDP"
  N=0
  for _ in $(seq 1 36); do
    RANGE=$(($(date +%s) - APPLY_START + 60)) # this run only: earlier runs are destroyed
    N="$(printf 'user = "%s"\n' "$LDP_SEARCH_AUTH" | curl -fsS -K - --max-time 20 -H 'Accept: application/json' -G \
      "https://$LDP_HOST/api/search/universal/relative" \
      --data-urlencode 'query=*' --data-urlencode "range=$RANGE" \
      --data-urlencode "filter=streams:$LDP_STREAM_ID" --data-urlencode 'limit=1' 2>/dev/null | jq -r '.total_results // 0')" || N=0
    [ "${N:-0}" -gt 0 ] && break
    sleep 10
  done
  [ "${N:-0}" -gt 0 ] || fail "no message in LDP stream $LDP_STREAM_ID since the apply"
  echo "LDP stream $LDP_STREAM_ID: $N messages since the apply"
  smoke_in_cluster_telemetry_checks ldp     # Prometheus, Grafana (Prometheus only), the probe
else
  smoke_in_cluster_telemetry_checks loki    # Prometheus, Loki, Grafana (both), the probe
fi
smoke_failover
smoke_pod_security
smoke_allow_list

step "OVH: the client NodePorts refuse this runner on the nodes' public IPs"
# lb_snat_cidrs admits the whole subnet. externalTrafficPolicy Local keeps an
# internet client's own address on a NodePort, so the client policy must
# still refuse this runner, outside flightsql_allowed_cidrs since the
# allow-list step: the subnet default opens no NodePort to the internet.
NODE_PORTS="$(kubectl -n qod get svc qod-client -o jsonpath='{.spec.ports[*].nodePort}')"
[ -n "$NODE_PORTS" ] || fail "qod-client has no node ports"
PUBLIC_IPS="$(kubectl get nodes -o jsonpath='{range .items[*].status.addresses[*]}{.address}{"\n"}{end}' | python3 -I -c '
import ipaddress, sys
seen = []
for line in sys.stdin:
    try:
        a = ipaddress.ip_address(line.strip())
    except ValueError:
        continue
    if a.version == 4 and a.is_global and str(a) not in seen:
        seen.append(str(a))
print(" ".join(seen))')"
if [ -z "$PUBLIC_IPS" ]; then
  [ "$PLAN" = free ] && fail "no node lists a public IPv4 address, although Free-plan nodes have one"
  echo "no node lists a public IP (plan $PLAN): nothing to probe"
else
  for ip in $PUBLIC_IPS; do
    for port in $NODE_PORTS; do
      tcp_open "$ip" "$port" && fail "node $ip accepts this runner on NodePort $port (outside flightsql_allowed_cidrs)"
    done
  done
  echo "NodePorts $NODE_PORTS refused or dropped on $PUBLIC_IPS"
fi

step "PASS"
PASSED=1
